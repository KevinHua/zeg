/// Stacked-pane title bar metadata and tab-span hit testing.
const utils = @import("utils");

/// Description of a stacked pane group's title bar.
///
/// The panes of the stack are drawn side by side as tabs
/// (`╔═│ [2/5] │ build │ logs │ shell │══╗`), with the active pane's title
/// highlighted in text only (no background, so it never merges with the tab
/// bar's selected tile above); tabs that do not fit are dropped starting with
/// the ones farthest from the active pane, so switching panes scrolls the
/// window along with the focus.
pub const StackTitleBar = struct {
    /// Left-hand indicator, drawn unchanged (e.g. `│ [2/5]`).
    indicator: []const u8,
    /// Titles of every pane in the stack, in creation order.
    titles: []const []const u8,
    /// 0-based index of the visible (active) pane in `titles`.
    focused: usize,
    /// ID of the visible pane; tags the rendered tab spans so a click can be
    /// matched to the stack it belongs to.
    visible_id: u32 = 0,
};

/// Separator that closes a complete stacked tab strip. Every segment of the
/// title bar is delimited by `│`: flush against the `═` border on the outside
/// and one space away from the text on the inside.
pub const STACK_STRIP_END = "│";
pub const STACK_STRIP_END_W: usize = 1;
/// Opening `│` before the first visible tab (or after the `…` when the left
/// side is elided), so every tab is delimited on both sides.
pub const STACK_STRIP_START_W: usize = 1;
/// `…` marker shown when titles are elided; the right-hand one is followed by
/// the closing `│` (so it costs two columns).
pub const STACK_MORE_LEFT_W: usize = 1;
pub const STACK_MORE_RIGHT_W: usize = 2;

/// A rendered tab on a stacked frame's top border. `start`/`end` are 0-based
/// screen columns; `index` is the pane's 0-based position in the stack
/// (creation order) and `visible_id` the pane that was displayed when the
/// frame was drawn (used to match clicks to the stack they belong to).
pub const StackTabSpan = struct { start: usize, end: usize, index: usize, visible_id: u32 };

/// Capacity of `StackTabSink` (a tab per pane of up to four stacks).
pub const MAX_STACK_TAB_SPANS: usize = 4 * utils.consts.MAX_PANES_PER_TAB;

/// Collects the tab spans of the stacked frames drawn in the last frame.
pub const StackTabSink = struct {
    spans: [MAX_STACK_TAB_SPANS]StackTabSpan = undefined,
    len: usize = 0,

    pub fn clear(self: *StackTabSink) void {
        self.len = 0;
    }

    pub fn add(self: *StackTabSink, span: StackTabSpan) void {
        if (self.len >= self.spans.len) return;
        self.spans[self.len] = span;
        self.len += 1;
    }

    /// Tab under `col` belonging to the stack shown as `visible_id`.
    pub fn hit(self: *const StackTabSink, visible_id: u32, col: usize) ?StackTabSpan {
        for (self.spans[0..self.len]) |span| {
            if (span.visible_id != visible_id) continue;
            if (col >= span.start and col < span.end) return span;
        }
        return null;
    }
};
