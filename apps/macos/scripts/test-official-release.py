#!/usr/bin/env python3
"""Offline checks for the official release entry point."""

import argparse
import base64
import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).with_name("official-release.py")
spec = importlib.util.spec_from_file_location("official_release", SCRIPT)
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)


class OfficialReleaseTests(unittest.TestCase):
    def test_dry_run_needs_no_credentials_and_never_writes_artifacts(self):
        with tempfile.TemporaryDirectory(prefix="a2s-release-test-", dir="/private/tmp") as temp:
            output = Path(temp) / "out"
            result = subprocess.run([sys.executable, SCRIPT, "dry-run", "--output", output],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0)
            self.assertIn("Dry run finished", result.stdout)
            self.assertIn("Developer ID Application certificate fingerprint", result.stdout)
            self.assertFalse(output.exists())

    def test_preflight_lists_missing_parameters_and_rejects_unconfirmed_release(self):
        for mode, expected, fragment in [
            ("preflight", 2, "Keychain profile name"),
            ("release", 1, "--confirm-notary-submission"),
        ]:
            result = subprocess.run([sys.executable, SCRIPT, mode], capture_output=True, text=True)
            self.assertEqual(result.returncode, expected)
            self.assertIn(fragment, result.stderr)

    def test_preflight_reports_unavailable_xcode_tools_and_explicit_keychain(self):
        args = argparse.Namespace(
            feed_url=None, public_key_file=None, team_id="TESTTEAM01", build=2, previous_build=1,
            identity="4A" * 20, notary_profile=None,
            keychain=Path("/nonexistent/agent2ssh-test.keychain-db"), notes=None,
            update_private_key=None, update_tool=None, output=None,
        )
        with (patch.object(release, "FILE_TOOLS", ()),
              patch.object(release.platform, "system", return_value="Darwin"),
              patch.object(release.platform, "machine", return_value="arm64"),
              patch.object(release, "xcode_tool_available", return_value=False),
              patch.object(release, "identity_available") as identity):
            _, errors = release.configuration(args, credential_checks=True, publishing=True)
        self.assertIn("The selected Keychain file is unavailable.", errors)
        self.assertIn("Install or select Xcode with notarytool available through xcrun.", errors)
        self.assertIn("Install or select Xcode with stapler available through xcrun.", errors)
        identity.assert_not_called()

    def test_https_feed_is_separate_from_other_updaters_and_loopback(self):
        # Parser-only addresses. These test values are never used for network I/O.
        self.assertTrue(release.official_feed("https://downloads.apple.com/fixture/native-update.json"))
        for disallowed in (
            "http://downloads.apple.com/native-update.json",
            "https://developer.apple.com/latest.json",
            "https://placeholder.apple.com/native-update.json",
            "https://a.example.org/native-update.json",
            "https://a.local/native-update.json",
            "https://[::1]/native-update.json",
            "https://192.168.0.1/native-update.json",
            "https://127.0.0.1/native-update.json",
            "https://user@downloads.apple.com/native-update.json",
            "https://downloads.apple.com:/native-update.json\n",
            "https://downloads.apple.com:65536/native-update.json",
            "https://downloads.apple.com/native-update.json#",
            "https://downloads.apple.com/native-update.json?preview=1",
        ):
            with self.subTest(disallowed=disallowed):
                self.assertFalse(release.official_feed(disallowed))

    def test_build_numbers_are_bounded_and_canonical(self):
        self.assertEqual(release.build_number("10"), 10)
        self.assertEqual(release.build_number("0"), 0)
        for invalid in ("01", "-1", "+3", "10000000000000000000", str(2**63)):
            with self.assertRaises(release.argparse.ArgumentTypeError):
                release.build_number(invalid)
        self.assertEqual(release.artifact_name(10), "Agent2SSH-Native-arm64-10.zip")

    def test_key_input_validation_preserves_private_file_permissions(self):
        with tempfile.TemporaryDirectory(prefix="a2s-release-test-", dir="/private/tmp") as temp:
            root = Path(temp)
            public = root / "public"
            public.write_bytes(base64.b64encode(bytes(32)))
            self.assertIsNone(release.public_key(public))
            public.write_bytes(base64.b64encode(bytes(range(32))) + b"\n")
            self.assertEqual(len(base64.b64decode(release.public_key(public))), 32)
            public.write_bytes(public.read_bytes() + b" " * 257)
            self.assertIsNone(release.public_key(public))
            private = root / "private"
            private.write_bytes(bytes(range(32)))
            private.chmod(0o644)
            self.assertFalse(release.credential_file(private))
            private.chmod(0o600)
            self.assertTrue(release.credential_file(private))
            link = root / "link"
            link.symlink_to(private)
            self.assertFalse(release.credential_file(link))

    def test_keychain_identity_is_exact_for_team_and_certificate_class(self):
        sha, team = "4A" * 20, "TESTTEAM01"
        def metadata(args, **_):
            self.assertEqual(args, ["/usr/bin/security", "find-identity", "-v", "-p", "codesigning"])
            text = (
                f'  1) {sha} "Apple Development: Fixture ({team})"\n'
                f'  2) {"5B"*20} "Developer ID Application: Fixture ({team})"\n'
            )
            return subprocess.CompletedProcess(args, 0, stdout=text)
        self.assertFalse(release.identity_available(sha, team, None, metadata))
        self.assertFalse(release.identity_available("5B" * 20, "WRONGTEAM1", None, metadata))
        self.assertTrue(release.identity_available("5b" * 20, team, None, metadata))

    def test_mock_notary_acceptance_requires_same_submission_and_accepted_status(self):
        identifier = "7eac4622-be5d-4c25-9eff-16ed689a66af"
        submission = '{"id":"' + identifier + '"}'
        accepted = '{"id":"' + identifier + '","status":"Accepted"}'
        credentials = ["--keychain-profile", "fixture"]
        with patch("builtins.print"), patch.object(release, "checked", side_effect=[submission, accepted]) as mock:
            self.assertEqual(release.submit_for_notarization(Path("test.zip"), credentials), identifier)
            self.assertIn("--no-wait", mock.call_args_list[0].args)
            self.assertEqual(mock.call_args_list[1].args[3:5], ("wait", identifier))
        rejected = accepted.replace("Accepted", "Invalid")
        unrelated = accepted.replace(identifier, "aa39946d-7dcb-47e2-b021-8d5eaa4f9170")
        for decision in (rejected, unrelated):
            with patch("builtins.print"), patch.object(release, "checked", side_effect=[submission, decision]):
                with self.assertRaises(release.ReleaseError):
                    release.submit_for_notarization(Path("test.zip"), credentials)

    def test_build_app_does_not_package_legacy_configured_feed(self):
        env = dict(os.environ, AGENT2SSH_NATIVE_UPDATE_FEED="legacy", PATH="/usr/bin:/bin")
        result = subprocess.run(
            ["/bin/bash", SCRIPT.with_name("build-app.sh"), "release"], env=env,
            capture_output=True, text=True,
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("official-release.py", result.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
