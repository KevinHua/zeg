/// Tile SDK prelude — re-exports common types for plugin authors.

pub const action = @import("tile").action;
pub const event = @import("tile").event;
pub const command = @import("tile").command;
pub const permission = @import("tile").permission;

pub const Action = action.Action;
pub const ActionName = action.ActionName;
pub const Event = event.Event;
pub const EventType = event.EventType;

pub const ZegPlugin = @import("tile").ZegPlugin;
pub const RenderOutput = @import("tile").RenderOutput;
pub const exportPlugin = @import("tile").exportPlugin;
