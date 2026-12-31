//! Discovery and routing names. Registration belongs to the daemon wiring.

pub const CONTEXT_CAPABILITY: &str = "hosts.context.v1";
pub const MEMORY_CAPABILITY: &str = "hosts.memory.v1";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RouteCapability {
    Either,
    Context,
    Memory,
    ByWriteOperation,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Route {
    pub operation: &'static str,
    pub method: &'static str,
    pub path: &'static str,
    pub capability: RouteCapability,
}

const fn post(operation: &'static str, path: &'static str, capability: RouteCapability) -> Route {
    Route {
        operation,
        method: "POST",
        path,
        capability,
    }
}

pub const SUMMARIES: Route = post(
    "summaries",
    "/host-context/summaries",
    RouteCapability::Either,
);
pub const HOST_INFO: Route = post("host_info", "/host-context/get", RouteCapability::Either);
pub const PROFILE_PATCH: Route = post(
    "profile_patch",
    "/host-context/patch",
    RouteCapability::Context,
);
pub const MEMORY_SEARCH: Route = post(
    "memory_search",
    "/host-context/memory/search",
    RouteCapability::Memory,
);
pub const MEMORY_READ: Route = post(
    "memory_read",
    "/host-context/memory/read",
    RouteCapability::Memory,
);
pub const MEMORY_WRITE: Route = post(
    "memory_write",
    "/host-context/memory/write",
    RouteCapability::Memory,
);
pub const MEMORY_HISTORY: Route = post(
    "memory_history",
    "/host-context/memory/history",
    RouteCapability::Memory,
);
pub const RECEIPT_LOOKUP: Route = post(
    "receipt_lookup",
    "/host-context/receipts/lookup",
    RouteCapability::ByWriteOperation,
);

pub const ROUTES: [Route; 8] = [
    SUMMARIES,
    HOST_INFO,
    PROFILE_PATCH,
    MEMORY_SEARCH,
    MEMORY_READ,
    MEMORY_WRITE,
    MEMORY_HISTORY,
    RECEIPT_LOOKUP,
];

pub const MCP_TOOL_GROUP: &str = "ops";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Tool {
    pub mcp: &'static str,
    pub cli: &'static str,
    pub route: Route,
}

pub const HOST_LIST: Tool = Tool {
    mcp: "ssh_list_hosts",
    cli: "host list",
    route: SUMMARIES,
};

pub const TOOLS: [Tool; 6] = [
    Tool {
        mcp: "ssh_host_info",
        cli: "host info",
        route: HOST_INFO,
    },
    Tool {
        mcp: "ssh_host_update",
        cli: "host profile set",
        route: PROFILE_PATCH,
    },
    Tool {
        mcp: "ssh_memory_search",
        cli: "host memory search",
        route: MEMORY_SEARCH,
    },
    Tool {
        mcp: "ssh_memory_read",
        cli: "host memory read",
        route: MEMORY_READ,
    },
    Tool {
        mcp: "ssh_memory_write",
        cli: "host memory write",
        route: MEMORY_WRITE,
    },
    Tool {
        mcp: "ssh_memory_history",
        cli: "host memory history",
        route: MEMORY_HISTORY,
    },
];
