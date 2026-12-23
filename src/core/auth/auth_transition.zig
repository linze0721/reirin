const credentials = @import("credentials.zig");
const model_provider = @import("../config/model_provider.zig");

pub const ProviderSwitchDecision = enum {
    no_change,
    busy,
    prepare,
};

const ProviderSwitchFacts = struct {
    current: model_provider.ProviderId,
    target: model_provider.ProviderId,
    target_credential_ready: bool,
    stream_active: bool,
    queued_prompts: usize,
};

pub fn provider_work_busy(stream_active: bool, queued_prompts: usize) bool {
    return stream_active or queued_prompts > 0;
}

pub fn decideProviderSwitch(facts: ProviderSwitchFacts) ProviderSwitchDecision {
    if (facts.current.eql(facts.target) and facts.target_credential_ready) {
        return .no_change;
    }
    if (provider_work_busy(facts.stream_active, facts.queued_prompts)) return .busy;
    return .prepare;
}

const CredentialAuthorityFacts = struct {
    provider: model_provider.ProviderId,
    source: credentials.Source,
};

pub const CredentialChange = enum {
    none,
    secret_only,
    authority,
};

pub fn decideCredentialChange(
    current: CredentialAuthorityFacts,
    candidate: CredentialAuthorityFacts,
    secret_changed: bool,
) CredentialChange {
    if (!current.provider.same_authority(candidate.provider) or
        current.source != candidate.source)
    {
        return .authority;
    }
    return if (secret_changed) .secret_only else .none;
}

test "provider switch state machine no-ops rejects busy work and prepares only idle changes" {
    const testing = @import("std").testing;
    const local = model_provider.ProviderId.named("local");
    const remote = model_provider.ProviderId.named("remote");
    try testing.expectEqual(ProviderSwitchDecision.no_change, decideProviderSwitch(.{ .current = local, .target = local, .target_credential_ready = true, .stream_active = true, .queued_prompts = 2 }));
    try testing.expectEqual(ProviderSwitchDecision.prepare, decideProviderSwitch(.{ .current = local, .target = local, .target_credential_ready = false, .stream_active = false, .queued_prompts = 0 }));
    try testing.expectEqual(ProviderSwitchDecision.busy, decideProviderSwitch(.{ .current = local, .target = local, .target_credential_ready = false, .stream_active = true, .queued_prompts = 0 }));
    try testing.expectEqual(ProviderSwitchDecision.busy, decideProviderSwitch(.{ .current = local, .target = remote, .target_credential_ready = false, .stream_active = false, .queued_prompts = 1 }));
    try testing.expectEqual(ProviderSwitchDecision.prepare, decideProviderSwitch(.{ .current = local, .target = remote, .target_credential_ready = true, .stream_active = false, .queued_prompts = 0 }));
}
