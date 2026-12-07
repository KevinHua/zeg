/// UI components for Zeg plugins.
///
/// Provides Text, Table, NestedList, and Ribbon components for plugin rendering.

pub const text = @import("text.zig");
pub const table = @import("table.zig");
pub const nested_list = @import("nested_list.zig");
pub const ribbon = @import("ribbon.zig");

// Re-export main types for convenience.
pub const Text = text.Text;
pub const Table = table.Table;
pub const NestedListItem = nested_list.NestedListItem;

// Re-export functions.
pub const printText = text.printText;
pub const printTextWithCoordinates = text.printTextWithCoordinates;
pub const serializeText = text.serializeText;
pub const serializeTextWithCoordinates = text.serializeTextWithCoordinates;

pub const printTable = table.printTable;
pub const printTableWithCoordinates = table.printTableWithCoordinates;
pub const serializeTable = table.serializeTable;
pub const serializeTableWithCoordinates = table.serializeTableWithCoordinates;

pub const printNestedList = nested_list.printNestedList;
pub const printNestedListWithCoordinates = nested_list.printNestedListWithCoordinates;
pub const serializeNestedList = nested_list.serializeNestedList;
pub const serializeNestedListWithCoordinates = nested_list.serializeNestedListWithCoordinates;

pub const printRibbon = ribbon.printRibbon;
pub const printRibbonWithCoordinates = ribbon.printRibbonWithCoordinates;
pub const serializeRibbon = ribbon.serializeRibbon;
pub const serializeRibbonWithCoordinates = ribbon.serializeRibbonWithCoordinates;
