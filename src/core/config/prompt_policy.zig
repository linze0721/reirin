const output_style = @import("output_style.zig");

pub const ModelPromptOverlayFn = *const fn (model: []const u8) ?[]const u8;

pub const Policy = struct {
    system_prompt: []const u8,
    model_prompt_overlay_fn: ?ModelPromptOverlayFn = null,
    output_style_prompt_fn: ?*const fn (output_style.Style) []const u8 = null,
    git_style_prompt: []const u8 = "",

    pub fn modelPromptOverlay(self: Policy, model: []const u8) ?[]const u8 {
        const overlay_fn = self.model_prompt_overlay_fn orelse return null;
        return overlay_fn(model);
    }

    pub fn outputStylePrompt(self: Policy, style: output_style.Style) []const u8 {
        const style_fn = self.output_style_prompt_fn orelse return "";
        return style_fn(style);
    }
};
