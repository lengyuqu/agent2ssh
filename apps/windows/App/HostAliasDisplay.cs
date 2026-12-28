using System;
using System.Globalization;

namespace Agent2SSHNative;

internal static class HostAliasDisplay
{
    internal static string Fit(string alias, double width, Func<string, double> measure)
    {
        if (width <= 0 || measure(alias) <= width) return alias;

        int[] elements = StringInfo.ParseCombiningCharacters(alias);
        int low = 1, high = elements.Length - 1;
        string fitting = "…";
        while (low <= high)
        {
            int kept = (low + high) / 2;
            // Most of the available space goes to the end, where roles and
            // instance numbers often differ. Trim at text element boundaries.
            int prefix = kept / 3;
            string candidate = alias[..elements[prefix]] + "…" + alias[elements[elements.Length - (kept - prefix)]..];
            if (measure(candidate) <= width)
            {
                fitting = candidate;
                low = kept + 1;
            }
            else high = kept - 1;
        }
        return fitting;
    }
}
