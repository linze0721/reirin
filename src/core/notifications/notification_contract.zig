/// Real native audio is available by default only on macOS; other platforms
/// keep terminal-bell playback opt-in. Restricted hosts do not adopt this default.
pub const native_default_enabled: bool = @import("builtin").os.tag == .macos;

pub const Preferences = struct {
    turn_end: bool = false,
    attention_required: bool = false,
    // Max retains the ordinary sound gates and enables additional direct cues.
    max: bool = false,
};

pub const Cue = enum {
    success,
    @"error",
    bloom,
    press,
    click,
    release,
    toggle,
};

pub const Kind = enum {
    turn_end,
    attention_required,
};

pub const Notification = struct {
    kind: Kind,
    cue: Cue = .success,
};
