//! Ref naming for agent status refs. Each agent owns exactly one ref,
//! so concurrent pushes from different agents never conflict.

pub const namespace = "refs/agents/";

/// Refspec used by fetch: only agent refs, never branches or tags.
pub const fetch_refspec = "+refs/agents/*:refs/agents/*";

// TODO: refName(agent_id), validateAgentId(agent_id)
