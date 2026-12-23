//! Motion engine: the declarative effect catalog, pure time sampling, and the
//! bounded set of active one-shot effects.

pub const spec = @import("motion/spec.zig");
pub const clock = @import("motion/clock.zig");
pub const effects = @import("motion/effects.zig");
pub const curves = @import("motion/curves.zig");

pub const Sample = clock.Sample;
pub const ColorCapability = spec.ColorCapability;
