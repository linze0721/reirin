const std = @import("std");
const i18n = @import("../i18n/i18n.zig");
const messages = i18n.tools;
const shared_theme = @import("../shared/theme.zig");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const command_policy = @import("command_policy.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const file_mutation_contract = @import("file_mutation_contract.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_args = @import("tool_args.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const terminal_contracts = @import("../terminal/contracts.zig");
const terminal_client_runtime = @import("../terminal/client.zig");
const terminal_ui_projection = @import("../terminal/ui_projection.zig");
const types = @import("../shared/types.zig");
const tool_mcp_runtime = @import("tool_mcp_runtime.zig");
const test_env = @import("../shared/test_env.zig");
const collections = @import("../shared/collections.zig");
const tool_result_errors = @import("tool_result_errors.zig");
const subagent_contract = @import("../subagent/model_contract.zig");
const test_builtin_tools = if (builtin.is_test)
    @import("../../builtins/tools.zig")
else
    struct {};

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;
const max_run_command_activity_bytes = 120;
const max_run_command_activity_source_bytes = max_run_command_activity_bytes * max_run_command_activity_bytes;
pub const max_run_command_reflow_bytes = max_run_command_activity_source_bytes;

const static_labels = std.StaticStringMap(*const [3][]const u8).initComptime(.{
    .{ messages.text(.en, .matching), &[3][]const u8{ messages.text(.en, .matching), messages.text(.zh, .matching), messages.text(.ja, .matching) } },
    .{ messages.text(.en, .matched), &[3][]const u8{ messages.text(.en, .matched), messages.text(.zh, .matched), messages.text(.ja, .matched) } },
    .{ messages.text(.en, .searching), &[3][]const u8{ messages.text(.en, .searching), messages.text(.zh, .searching), messages.text(.ja, .searching) } },
    .{ messages.text(.en, .searched), &[3][]const u8{ messages.text(.en, .searched), messages.text(.zh, .searched), messages.text(.ja, .searched) } },
    .{ messages.text(.en, .reading), &[3][]const u8{ messages.text(.en, .reading), messages.text(.zh, .reading), messages.text(.ja, .reading) } },
    .{ messages.text(.en, .read), &[3][]const u8{ messages.text(.en, .read), messages.text(.zh, .read), messages.text(.ja, .read) } },
    .{ messages.text(.en, .mapping), &[3][]const u8{ messages.text(.en, .mapping), messages.text(.zh, .mapping), messages.text(.ja, .mapping) } },
    .{ messages.text(.en, .mapped), &[3][]const u8{ messages.text(.en, .mapped), messages.text(.zh, .mapped), messages.text(.ja, .mapped) } },
    .{ messages.text(.en, .assessing), &[3][]const u8{ messages.text(.en, .assessing), messages.text(.zh, .assessing), messages.text(.ja, .assessing) } },
    .{ messages.text(.en, .assessed), &[3][]const u8{ messages.text(.en, .assessed), messages.text(.zh, .assessed), messages.text(.ja, .assessed) } },
    .{ messages.text(.en, .writing), &[3][]const u8{ messages.text(.en, .writing), messages.text(.zh, .writing), messages.text(.ja, .writing) } },
    .{ messages.text(.en, .wrote), &[3][]const u8{ messages.text(.en, .wrote), messages.text(.zh, .wrote), messages.text(.ja, .wrote) } },
    .{ messages.text(.en, .editing), &[3][]const u8{ messages.text(.en, .editing), messages.text(.zh, .editing), messages.text(.ja, .editing) } },
    .{ messages.text(.en, .edited), &[3][]const u8{ messages.text(.en, .edited), messages.text(.zh, .edited), messages.text(.ja, .edited) } },
    .{ messages.text(.en, .fetching), &[3][]const u8{ messages.text(.en, .fetching), messages.text(.zh, .fetching), messages.text(.ja, .fetching) } },
    .{ messages.text(.en, .fetched), &[3][]const u8{ messages.text(.en, .fetched), messages.text(.zh, .fetched), messages.text(.ja, .fetched) } },
    .{ messages.text(.en, .running_action), &[3][]const u8{ messages.text(.en, .running_action), messages.text(.zh, .running_action), messages.text(.ja, .running_action) } },
    .{ messages.text(.en, .ran), &[3][]const u8{ messages.text(.en, .ran), messages.text(.zh, .ran), messages.text(.ja, .ran) } },
    .{ messages.text(.en, .finding_a_tool), &[3][]const u8{ messages.text(.en, .finding_a_tool), messages.text(.zh, .finding_a_tool), messages.text(.ja, .finding_a_tool) } },
    .{ messages.text(.en, .found_a_tool), &[3][]const u8{ messages.text(.en, .found_a_tool), messages.text(.zh, .found_a_tool), messages.text(.ja, .found_a_tool) } },
    .{ messages.text(.en, .loading_skill), &[3][]const u8{ messages.text(.en, .loading_skill), messages.text(.zh, .loading_skill), messages.text(.ja, .loading_skill) } },
    .{ messages.text(.en, .loaded_skill), &[3][]const u8{ messages.text(.en, .loaded_skill), messages.text(.zh, .loaded_skill), messages.text(.ja, .loaded_skill) } },
    .{ messages.text(.en, .installing_skill), &[3][]const u8{ messages.text(.en, .installing_skill), messages.text(.zh, .installing_skill), messages.text(.ja, .installing_skill) } },
    .{ messages.text(.en, .installed_skill), &[3][]const u8{ messages.text(.en, .installed_skill), messages.text(.zh, .installed_skill), messages.text(.ja, .installed_skill) } },
    .{ messages.text(.en, .managing), &[3][]const u8{ messages.text(.en, .managing), messages.text(.zh, .managing), messages.text(.ja, .managing) } },
    .{ messages.text(.en, .managed), &[3][]const u8{ messages.text(.en, .managed), messages.text(.zh, .managed), messages.text(.ja, .managed) } },
    .{ messages.text(.en, .selecting_mcp_tool), &[3][]const u8{ messages.text(.en, .selecting_mcp_tool), messages.text(.zh, .selecting_mcp_tool), messages.text(.ja, .selecting_mcp_tool) } },
    .{ messages.text(.en, .selected_mcp_tool), &[3][]const u8{ messages.text(.en, .selected_mcp_tool), messages.text(.zh, .selected_mcp_tool), messages.text(.ja, .selected_mcp_tool) } },
    .{ messages.text(.en, .using_mcp_feature), &[3][]const u8{ messages.text(.en, .using_mcp_feature), messages.text(.zh, .using_mcp_feature), messages.text(.ja, .using_mcp_feature) } },
    .{ messages.text(.en, .used_mcp_feature), &[3][]const u8{ messages.text(.en, .used_mcp_feature), messages.text(.zh, .used_mcp_feature), messages.text(.ja, .used_mcp_feature) } },
    .{ messages.text(.en, .asking), &[3][]const u8{ messages.text(.en, .asking), messages.text(.zh, .asking), messages.text(.ja, .asking) } },
    .{ messages.text(.en, .asked), &[3][]const u8{ messages.text(.en, .asked), messages.text(.zh, .asked), messages.text(.ja, .asked) } },
    .{ messages.text(.en, .looking_at_an_image), &[3][]const u8{ messages.text(.en, .looking_at_an_image), messages.text(.zh, .looking_at_an_image), messages.text(.ja, .looking_at_an_image) } },
    .{ messages.text(.en, .looked_at_an_image), &[3][]const u8{ messages.text(.en, .looked_at_an_image), messages.text(.zh, .looked_at_an_image), messages.text(.ja, .looked_at_an_image) } },
    .{ messages.text(.en, .asking_another_model), &[3][]const u8{ messages.text(.en, .asking_another_model), messages.text(.zh, .asking_another_model), messages.text(.ja, .asking_another_model) } },
    .{ messages.text(.en, .asked_another_model), &[3][]const u8{ messages.text(.en, .asked_another_model), messages.text(.zh, .asked_another_model), messages.text(.ja, .asked_another_model) } },
    .{ messages.text(.en, .using_shinu), &[3][]const u8{ messages.text(.en, .using_shinu), messages.text(.zh, .using_shinu), messages.text(.ja, .using_shinu) } },
    .{ messages.text(.en, .used_shinu), &[3][]const u8{ messages.text(.en, .used_shinu), messages.text(.zh, .used_shinu), messages.text(.ja, .used_shinu) } },
    .{ messages.text(.en, .ranking), &[3][]const u8{ messages.text(.en, .ranking), messages.text(.zh, .ranking), messages.text(.ja, .ranking) } },
    .{ messages.text(.en, .ranked), &[3][]const u8{ messages.text(.en, .ranked), messages.text(.zh, .ranked), messages.text(.ja, .ranked) } },
    .{ messages.text(.en, .locating), &[3][]const u8{ messages.text(.en, .locating), messages.text(.zh, .locating), messages.text(.ja, .locating) } },
    .{ messages.text(.en, .located), &[3][]const u8{ messages.text(.en, .located), messages.text(.zh, .located), messages.text(.ja, .located) } },
    .{ messages.text(.en, .controlling_desktop), &[3][]const u8{ messages.text(.en, .controlling_desktop), messages.text(.zh, .controlling_desktop), messages.text(.ja, .controlling_desktop) } },
    .{ messages.text(.en, .controlled_desktop), &[3][]const u8{ messages.text(.en, .controlled_desktop), messages.text(.zh, .controlled_desktop), messages.text(.ja, .controlled_desktop) } },
    .{ messages.text(.en, .reading_skill_resource), &[3][]const u8{ messages.text(.en, .reading_skill_resource), messages.text(.zh, .reading_skill_resource), messages.text(.ja, .reading_skill_resource) } },
    .{ messages.text(.en, .read_skill_resource), &[3][]const u8{ messages.text(.en, .read_skill_resource), messages.text(.zh, .read_skill_resource), messages.text(.ja, .read_skill_resource) } },
    .{ messages.text(.en, .waiting_for), &[3][]const u8{ messages.text(.en, .waiting_for), messages.text(.zh, .waiting_for), messages.text(.ja, .waiting_for) } },
    .{ messages.text(.en, .observed), &[3][]const u8{ messages.text(.en, .observed), messages.text(.zh, .observed), messages.text(.ja, .observed) } },
    .{ messages.text(.en, .sending_input_to), &[3][]const u8{ messages.text(.en, .sending_input_to), messages.text(.zh, .sending_input_to), messages.text(.ja, .sending_input_to) } },
    .{ messages.text(.en, .sent_input_to), &[3][]const u8{ messages.text(.en, .sent_input_to), messages.text(.zh, .sent_input_to), messages.text(.ja, .sent_input_to) } },
    .{ messages.text(.en, .stopping), &[3][]const u8{ messages.text(.en, .stopping), messages.text(.zh, .stopping), messages.text(.ja, .stopping) } },
    .{ messages.text(.en, .stopped), &[3][]const u8{ messages.text(.en, .stopped), messages.text(.zh, .stopped), messages.text(.ja, .stopped) } },
    .{ messages.text(.en, .pattern), &[3][]const u8{ messages.text(.en, .pattern), messages.text(.zh, .pattern), messages.text(.ja, .pattern) } },
    .{ messages.text(.en, .file), &[3][]const u8{ messages.text(.en, .file), messages.text(.zh, .file), messages.text(.ja, .file) } },
    .{ messages.text(.en, .architecture), &[3][]const u8{ messages.text(.en, .architecture), messages.text(.zh, .architecture), messages.text(.ja, .architecture) } },
    .{ messages.text(.en, .url), &[3][]const u8{ messages.text(.en, .url), messages.text(.zh, .url), messages.text(.ja, .url) } },
    .{ messages.text(.en, .web), &[3][]const u8{ messages.text(.en, .web), messages.text(.zh, .web), messages.text(.ja, .web) } },
    .{ messages.text(.en, .shell_request), &[3][]const u8{ messages.text(.en, .shell_request), messages.text(.zh, .shell_request), messages.text(.ja, .shell_request) } },
    .{ messages.text(.en, .capabilities), &[3][]const u8{ messages.text(.en, .capabilities), messages.text(.zh, .capabilities), messages.text(.ja, .capabilities) } },
    .{ messages.text(.en, .skill), &[3][]const u8{ messages.text(.en, .skill), messages.text(.zh, .skill), messages.text(.ja, .skill) } },
    .{ messages.text(.en, .subagent), &[3][]const u8{ messages.text(.en, .subagent), messages.text(.zh, .subagent), messages.text(.ja, .subagent) } },
    .{ messages.text(.en, .dynamic_tool), &[3][]const u8{ messages.text(.en, .dynamic_tool), messages.text(.zh, .dynamic_tool), messages.text(.ja, .dynamic_tool) } },
    .{ messages.text(.en, .resource_or_prompt), &[3][]const u8{ messages.text(.en, .resource_or_prompt), messages.text(.zh, .resource_or_prompt), messages.text(.ja, .resource_or_prompt) } },
    .{ messages.text(.en, .images), &[3][]const u8{ messages.text(.en, .images), messages.text(.zh, .images), messages.text(.ja, .images) } },
    .{ messages.text(.en, .tool_result), &[3][]const u8{ messages.text(.en, .tool_result), messages.text(.zh, .tool_result), messages.text(.ja, .tool_result) } },
    .{ messages.text(.en, .conventions), &[3][]const u8{ messages.text(.en, .conventions), messages.text(.zh, .conventions), messages.text(.ja, .conventions) } },
    .{ messages.text(.en, .second_model), &[3][]const u8{ messages.text(.en, .second_model), messages.text(.zh, .second_model), messages.text(.ja, .second_model) } },
    .{ messages.text(.en, .remote_vm), &[3][]const u8{ messages.text(.en, .remote_vm), messages.text(.zh, .remote_vm), messages.text(.ja, .remote_vm) } },
    .{ messages.text(.en, .candidates), &[3][]const u8{ messages.text(.en, .candidates), messages.text(.zh, .candidates), messages.text(.ja, .candidates) } },
    .{ messages.text(.en, .screenshot), &[3][]const u8{ messages.text(.en, .screenshot), messages.text(.zh, .screenshot), messages.text(.ja, .screenshot) } },
    .{ messages.text(.en, .mcp_server), &[3][]const u8{ messages.text(.en, .mcp_server), messages.text(.zh, .mcp_server), messages.text(.ja, .mcp_server) } },
    .{ messages.text(.en, .command), &[3][]const u8{ messages.text(.en, .command), messages.text(.zh, .command), messages.text(.ja, .command) } },
    .{ messages.text(.en, .shell_execution), &[3][]const u8{ messages.text(.en, .shell_execution), messages.text(.zh, .shell_execution), messages.text(.ja, .shell_execution) } },
    .{ messages.text(.en, .agent), &[3][]const u8{ messages.text(.en, .agent), messages.text(.zh, .agent), messages.text(.ja, .agent) } },
    .{ messages.text(.en, .running), &[3][]const u8{ messages.text(.en, .running), messages.text(.zh, .running), messages.text(.ja, .running) } },
    .{ messages.text(.en, .done), &[3][]const u8{ messages.text(.en, .done), messages.text(.zh, .done), messages.text(.ja, .done) } },
    .{ messages.text(.en, .failed), &[3][]const u8{ messages.text(.en, .failed), messages.text(.zh, .failed), messages.text(.ja, .failed) } },
    .{ messages.text(.en, .cancelled), &[3][]const u8{ messages.text(.en, .cancelled), messages.text(.zh, .cancelled), messages.text(.ja, .cancelled) } },
    .{ messages.text(.en, .failed_label), &[3][]const u8{ messages.text(.en, .failed_label), messages.text(.zh, .failed_label), messages.text(.ja, .failed_label) } },
    .{ messages.text(.en, .busy_label), &[3][]const u8{ messages.text(.en, .busy_label), messages.text(.zh, .busy_label), messages.text(.ja, .busy_label) } },
    .{ messages.text(.en, .interrupted_label), &[3][]const u8{ messages.text(.en, .interrupted_label), messages.text(.zh, .interrupted_label), messages.text(.ja, .interrupted_label) } },
    .{ messages.text(.en, .cancelled_label), &[3][]const u8{ messages.text(.en, .cancelled_label), messages.text(.zh, .cancelled_label), messages.text(.ja, .cancelled_label) } },
    .{ messages.text(.en, .denied_label), &[3][]const u8{ messages.text(.en, .denied_label), messages.text(.zh, .denied_label), messages.text(.ja, .denied_label) } },
    .{ messages.text(.en, .message_not_sent_to), &[3][]const u8{ messages.text(.en, .message_not_sent_to), messages.text(.zh, .message_not_sent_to), messages.text(.ja, .message_not_sent_to) } },
    .{ messages.text(.en, .queued), &[3][]const u8{ messages.text(.en, .queued), messages.text(.zh, .queued), messages.text(.ja, .queued) } },
    .{ messages.text(.en, .applied), &[3][]const u8{ messages.text(.en, .applied), messages.text(.zh, .applied), messages.text(.ja, .applied) } },
    .{ messages.text(.en, .not_applied), &[3][]const u8{ messages.text(.en, .not_applied), messages.text(.zh, .not_applied), messages.text(.ja, .not_applied) } },
    .{ messages.text(.en, .thinking), &[3][]const u8{ messages.text(.en, .thinking), messages.text(.zh, .thinking), messages.text(.ja, .thinking) } },
    .{ messages.text(.en, .working), &[3][]const u8{ messages.text(.en, .working), messages.text(.zh, .working), messages.text(.ja, .working) } },
    .{ messages.text(.en, .waiting_for_approval), &[3][]const u8{ messages.text(.en, .waiting_for_approval), messages.text(.zh, .waiting_for_approval), messages.text(.ja, .waiting_for_approval) } },
    .{ messages.text(.en, .still_running), &[3][]const u8{ messages.text(.en, .still_running), messages.text(.zh, .still_running), messages.text(.ja, .still_running) } },
    .{ messages.text(.en, .started_in_background), &[3][]const u8{ messages.text(.en, .started_in_background), messages.text(.zh, .started_in_background), messages.text(.ja, .started_in_background) } },
    .{ messages.text(.en, .permission_denied), &[3][]const u8{ messages.text(.en, .permission_denied), messages.text(.zh, .permission_denied), messages.text(.ja, .permission_denied) } },
    .{ messages.text(.en, .cancelled_by_you), &[3][]const u8{ messages.text(.en, .cancelled_by_you), messages.text(.zh, .cancelled_by_you), messages.text(.ja, .cancelled_by_you) } },
    .{ messages.text(.en, .interrupted), &[3][]const u8{ messages.text(.en, .interrupted), messages.text(.zh, .interrupted), messages.text(.ja, .interrupted) } },
    .{ messages.text(.en, .invalid_missing_field), &[3][]const u8{ messages.text(.en, .invalid_missing_field), messages.text(.zh, .invalid_missing_field), messages.text(.ja, .invalid_missing_field) } },
    .{ messages.text(.en, .invalid_field_type), &[3][]const u8{ messages.text(.en, .invalid_field_type), messages.text(.zh, .invalid_field_type), messages.text(.ja, .invalid_field_type) } },
    .{ messages.text(.en, .invalid_action), &[3][]const u8{ messages.text(.en, .invalid_action), messages.text(.zh, .invalid_action), messages.text(.ja, .invalid_action) } },
    .{ messages.text(.en, .invalid_json), &[3][]const u8{ messages.text(.en, .invalid_json), messages.text(.zh, .invalid_json), messages.text(.ja, .invalid_json) } },
    .{ messages.text(.en, .invalid_task), &[3][]const u8{ messages.text(.en, .invalid_task), messages.text(.zh, .invalid_task), messages.text(.ja, .invalid_task) } },
    .{ messages.text(.en, .invalid_message), &[3][]const u8{ messages.text(.en, .invalid_message), messages.text(.zh, .invalid_message), messages.text(.ja, .invalid_message) } },
    .{ messages.text(.en, .invalid_instructions), &[3][]const u8{ messages.text(.en, .invalid_instructions), messages.text(.zh, .invalid_instructions), messages.text(.ja, .invalid_instructions) } },
    .{ messages.text(.en, .invalid_effort), &[3][]const u8{ messages.text(.en, .invalid_effort), messages.text(.zh, .invalid_effort), messages.text(.ja, .invalid_effort) } },
    .{ messages.text(.en, .invalid_model), &[3][]const u8{ messages.text(.en, .invalid_model), messages.text(.zh, .invalid_model), messages.text(.ja, .invalid_model) } },
    .{ messages.text(.en, .invalid_agent), &[3][]const u8{ messages.text(.en, .invalid_agent), messages.text(.zh, .invalid_agent), messages.text(.ja, .invalid_agent) } },
    .{ messages.text(.en, .child_not_persistent), &[3][]const u8{ messages.text(.en, .child_not_persistent), messages.text(.zh, .child_not_persistent), messages.text(.ja, .child_not_persistent) } },
    .{ messages.text(.en, .child_unavailable), &[3][]const u8{ messages.text(.en, .child_unavailable), messages.text(.zh, .child_unavailable), messages.text(.ja, .child_unavailable) } },
    .{ messages.text(.en, .child_busy), &[3][]const u8{ messages.text(.en, .child_busy), messages.text(.zh, .child_busy), messages.text(.ja, .child_busy) } },
    .{ messages.text(.en, .unknown_model), &[3][]const u8{ messages.text(.en, .unknown_model), messages.text(.zh, .unknown_model), messages.text(.ja, .unknown_model) } },
    .{ messages.text(.en, .ambiguous_model), &[3][]const u8{ messages.text(.en, .ambiguous_model), messages.text(.zh, .ambiguous_model), messages.text(.ja, .ambiguous_model) } },
    .{ messages.text(.en, .child_result_unavailable), &[3][]const u8{ messages.text(.en, .child_result_unavailable), messages.text(.zh, .child_result_unavailable), messages.text(.ja, .child_result_unavailable) } },
    .{ messages.text(.en, .feedback_not_applied), &[3][]const u8{ messages.text(.en, .feedback_not_applied), messages.text(.zh, .feedback_not_applied), messages.text(.ja, .feedback_not_applied) } },
    .{ messages.text(.en, .operation_conflict), &[3][]const u8{ messages.text(.en, .operation_conflict), messages.text(.zh, .operation_conflict), messages.text(.ja, .operation_conflict) } },
    .{ messages.text(.en, .feedback_capacity), &[3][]const u8{ messages.text(.en, .feedback_capacity), messages.text(.zh, .feedback_capacity), messages.text(.ja, .feedback_capacity) } },
    .{ messages.text(.en, .rendering_visual), &[3][]const u8{ messages.text(.en, .rendering_visual), messages.text(.zh, .rendering_visual), messages.text(.ja, .rendering_visual) } },
    .{ messages.text(.en, .rendered_visual), &[3][]const u8{ messages.text(.en, .rendered_visual), messages.text(.zh, .rendered_visual), messages.text(.ja, .rendered_visual) } },
    .{ messages.text(.en, .visual), &[3][]const u8{ messages.text(.en, .visual), messages.text(.zh, .visual), messages.text(.ja, .visual) } },
    .{ messages.text(.en, .invalid_unknown_field), &[3][]const u8{ messages.text(.en, .invalid_unknown_field), messages.text(.zh, .invalid_unknown_field), messages.text(.ja, .invalid_unknown_field) } },
    .{ messages.text(.en, .child_failed), &[3][]const u8{ messages.text(.en, .child_failed), messages.text(.zh, .child_failed), messages.text(.ja, .child_failed) } },
    .{ messages.text(.en, .allowed), &[3][]const u8{ messages.text(.en, .allowed), messages.text(.zh, .allowed), messages.text(.ja, .allowed) } },
    .{ messages.text(.en, .blocked), &[3][]const u8{ messages.text(.en, .blocked), messages.text(.zh, .blocked), messages.text(.ja, .blocked) } },
    .{ messages.text(.en, .risk_discard), &[3][]const u8{ messages.text(.en, .risk_discard), messages.text(.zh, .risk_discard), messages.text(.ja, .risk_discard) } },
    .{ messages.text(.en, .risk_remove), &[3][]const u8{ messages.text(.en, .risk_remove), messages.text(.zh, .risk_remove), messages.text(.ja, .risk_remove) } },
    .{ messages.text(.en, .safer_git), &[3][]const u8{ messages.text(.en, .safer_git), messages.text(.zh, .safer_git), messages.text(.ja, .safer_git) } },
    .{ messages.text(.en, .safer_targets), &[3][]const u8{ messages.text(.en, .safer_targets), messages.text(.zh, .safer_targets), messages.text(.ja, .safer_targets) } },
    .{ messages.text(.en, .safer_read), &[3][]const u8{ messages.text(.en, .safer_read), messages.text(.zh, .safer_read), messages.text(.ja, .safer_read) } },
    .{ messages.text(.en, .safer_glob), &[3][]const u8{ messages.text(.en, .safer_glob), messages.text(.zh, .safer_glob), messages.text(.ja, .safer_glob) } },
    .{ messages.text(.en, .safer_grep), &[3][]const u8{ messages.text(.en, .safer_grep), messages.text(.zh, .safer_grep), messages.text(.ja, .safer_grep) } },
    .{ messages.text(.en, .completed_label), &[3][]const u8{ messages.text(.en, .completed_label), messages.text(.zh, .completed_label), messages.text(.ja, .completed_label) } },
    .{ messages.text(.en, .tool_call), &[3][]const u8{ messages.text(.en, .tool_call), messages.text(.zh, .tool_call), messages.text(.ja, .tool_call) } },
    .{ messages.text(.en, .running_mcp), &[3][]const u8{ messages.text(.en, .running_mcp), messages.text(.zh, .running_mcp), messages.text(.ja, .running_mcp) } },
    .{ messages.text(.en, .ran_mcp), &[3][]const u8{ messages.text(.en, .ran_mcp), messages.text(.zh, .ran_mcp), messages.text(.ja, .ran_mcp) } },
    .{ messages.text(.en, .mcp_progress), &[3][]const u8{ messages.text(.en, .mcp_progress), messages.text(.zh, .mcp_progress), messages.text(.ja, .mcp_progress) } },
    .{ messages.text(.en, .converting), &[3][]const u8{ messages.text(.en, .converting), messages.text(.zh, .converting), messages.text(.ja, .converting) } },
    .{ messages.text(.en, .runtime_deferred), &[3][]const u8{ messages.text(.en, .runtime_deferred), messages.text(.zh, .runtime_deferred), messages.text(.ja, .runtime_deferred) } },
    .{ messages.text(.en, .runtime_stopped_waiting), &[3][]const u8{ messages.text(.en, .runtime_stopped_waiting), messages.text(.zh, .runtime_stopped_waiting), messages.text(.ja, .runtime_stopped_waiting) } },
    .{ messages.text(.en, .session_label), &[3][]const u8{ messages.text(.en, .session_label), messages.text(.zh, .session_label), messages.text(.ja, .session_label) } },
});

/// Localizes only fixed host presentation metadata. Unknown extension labels stay raw.
/// Never pass tool arguments, names, output, or other user-controlled text here.
pub fn staticLabel(locale: i18n.Locale, english: []const u8) []const u8 {
    if (locale == .en) return english;
    const translations = static_labels.get(english) orelse return english;
    return translations[@intFromEnum(locale)];
}

fn isLabel(locale: i18n.Locale, label: []const u8, comptime key: messages.Msg) bool {
    return std.mem.eql(u8, label, messages.text(.en, key)) or std.mem.eql(u8, label, messages.text(locale, key));
}

fn allocMessage(alloc: Allocator, locale: i18n.Locale, comptime key: messages.Msg, args: anytype) Allocator.Error![]u8 {
    return switch (locale) {
        inline else => |selected| std.fmt.allocPrint(alloc, messages.text(selected, key), args),
    };
}

fn bufMessage(buf: []u8, locale: i18n.Locale, comptime key: messages.Msg, args: anytype) error{NoSpaceLeft}![]u8 {
    return switch (locale) {
        inline else => |selected| std.fmt.bufPrint(buf, messages.text(selected, key), args),
    };
}

pub const ToolActionInput = struct {
    locale: i18n.Locale = .en,
    tool_registry: tool_dispatch.Registry,
    call: ToolCall,
    workspace_root: []const u8 = "",
    display_target: ?[]const u8 = null,
    is_available_dynamic_mcp_tool: bool = false,
};

const SubagentActionState = union(enum) {
    identity,
    active,
    pending,
    completed,
    feedback: types.SteeringDelivery,
    stopped: []const u8,
};

const SubagentAction = struct {
    label: []u8,
    detail: []u8,

    pub fn deinit(self: SubagentAction, alloc: Allocator) void {
        mem_utils.free(alloc, self.label);
        mem_utils.free(alloc, self.detail);
    }
};

/// The caller owns the returned label and detail. Invalid requests have no projection.
pub fn subagentAction(
    alloc: Allocator,
    locale: i18n.Locale,
    call: ToolCall,
    state: SubagentActionState,
) Allocator.Error!?SubagentAction {
    if (!std.mem.eql(u8, call.name, "subagent")) return null;
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();
    const outer = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    const args = if (outer.get("request")) |request| switch (request) {
        .object => |object| object,
        else => return null,
    } else outer;
    const action = tool_args.optionalStringArg(args, "action") orelse return null;
    const named = std.mem.eql(u8, action, "message");
    if (!named and !std.mem.eql(u8, action, "run")) {
        const operation = std.meta.stringToEnum(subagent_contract.Action, action) orelse return null;
        if (state == .feedback) return null;
        const raw_target = switch (operation) {
            .snapshot, .fork, .use, .comment => tool_args.optionalStringArg(args, "agent") orelse return null,
            .publish, .asset_comment, .asset_comments => tool_args.optionalStringArg(args, "asset") orelse return null,
            .snapshots, .comments => tool_args.optionalStringArg(args, "agent") orelse "",
            .assets => tool_args.optionalStringArg(args, "asset") orelse "",
            .memorial => "",
            .wait => "",
            .cancel => tool_args.optionalStringArg(args, "agent") orelse "",
            .run, .message => unreachable,
        };
        const raw_detail = switch (operation) {
            .snapshot => tool_args.optionalStringArg(args, "label") orelse "",
            .fork, .publish => tool_args.optionalStringArg(args, "snapshot") orelse return null,
            .use, .asset_comments => tool_args.optionalStringArg(args, "version") orelse return null,
            .comment, .asset_comment => tool_args.optionalStringArg(args, "message") orelse return null,
            .memorial => tool_args.optionalStringArg(args, "bio") orelse return null,
            else => "",
        };
        const target = try text_utils.encodeTerminalSafeInline(scratch, raw_target, 64);
        const preview = try subagentPreview(scratch, raw_detail);
        const label = if (state == .stopped)
            try std.fmt.allocPrint(alloc, "{s} {s} {s}{s}{s}", .{ staticLabel(locale, state.stopped), messages.text(locale, .subagent), action, if (target.bytes.len == 0) "" else " ", target.bytes })
        else
            try std.fmt.allocPrint(alloc, "{s} {s}{s}{s}", .{ messages.text(locale, .subagent), action, if (target.bytes.len == 0) "" else " ", target.bytes });
        errdefer mem_utils.free(alloc, label);
        return .{ .label = label, .detail = try mem_utils.dupe(alloc, preview) };
    }
    if (state == .feedback and !named) return null;
    const raw_name = if (named) tool_args.optionalStringArg(args, "agent") orelse return null else messages.text(locale, .agent);
    const raw_preview = tool_args.optionalStringArg(args, if (named) "message" else "task") orelse return null;
    const name = try text_utils.encodeTerminalSafe(scratch, raw_name, 64);
    const preview = try subagentPreview(scratch, raw_preview);
    const label = switch (state) {
        .identity => try mem_utils.dupe(alloc, name.bytes),
        .active, .pending => try allocMessage(alloc, locale, .agent_running, .{name.bytes}),
        .completed => try allocMessage(alloc, locale, .agent_done, .{name.bytes}),
        .feedback => |delivery| try allocMessage(alloc, locale, .agent_feedback, .{ name.bytes, switch (delivery) {
            .queued => messages.text(locale, .queued),
            .applied => messages.text(locale, .applied),
            .not_applied => messages.text(locale, .not_applied),
        } }),
        .stopped => |reason| if (isLabel(locale, reason, .failed_label))
            try allocMessage(alloc, locale, .agent_failed, .{name.bytes})
        else if (isLabel(locale, reason, .busy_label))
            try allocMessage(alloc, locale, .agent_busy, .{name.bytes})
        else if (isLabel(locale, reason, .cancelled_label) or isLabel(locale, reason, .interrupted_label))
            try allocMessage(alloc, locale, .agent_cancelled, .{name.bytes})
        else
            try std.fmt.allocPrint(alloc, "{s} {s}", .{ staticLabel(locale, reason), name.bytes }),
    };
    errdefer mem_utils.free(alloc, label);
    const detail = try mem_utils.dupe(alloc, preview);
    return .{ .label = label, .detail = detail };
}

/// The one naming rule for subagents in the UI: a named child shows its agent
/// name; an anonymous run shows `agent N`, where N is its 1-based order among
/// the anonymous runs of the parent session (0 when not yet admitted). Raw
/// child ids are never displayed. Returns `agent` or a slice of `buf`.
pub fn subagentDisplayName(buf: []u8, locale: i18n.Locale, agent: ?[]const u8, run_ordinal: u32) []const u8 {
    if (agent) |name| return name;
    if (run_ordinal == 0) return messages.text(locale, .agent);
    return bufMessage(buf, locale, .agent_number, .{run_ordinal}) catch messages.text(locale, .agent);
}

pub const SubagentRowState = enum {
    running,
    done,
    failed,
    cancelled,

    pub fn glyph(self: SubagentRowState) []const u8 {
        return switch (self) {
            .running => "⠧",
            .done => "✓",
            .failed => "✗",
            .cancelled => "⊘",
        };
    }

    pub fn word(self: SubagentRowState, locale: i18n.Locale) []const u8 {
        return switch (self) {
            .running => messages.text(locale, .running),
            .done => messages.text(locale, .done),
            .failed => messages.text(locale, .failed),
            .cancelled => messages.text(locale, .cancelled),
        };
    }

    pub fn fromGlyph(text: []const u8) ?SubagentRowState {
        for ([_]SubagentRowState{ .running, .done, .failed, .cancelled }) |state| {
            if (std.mem.startsWith(u8, text, state.glyph())) return state;
        }
        return null;
    }
};

/// Request identity of a subagent call: the agent name for `message`, null
/// for an anonymous `run`, and the bounded single-line task or message preview.
const SubagentRequest = struct {
    agent: ?[]const u8,
    preview: []const u8,
};

/// Slices live in `arena`. Null for calls that are not well-formed subagent requests.
pub fn subagentRequest(arena: Allocator, call: ToolCall) Allocator.Error!?SubagentRequest {
    if (!std.mem.eql(u8, call.name, "subagent")) return null;
    const outer = tool_args.parseToolArgsObject(arena, call.arguments_json) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    const args = if (outer.get("request")) |request| switch (request) {
        .object => |object| object,
        else => return null,
    } else outer;
    const action = tool_args.optionalStringArg(args, "action") orelse return null;
    const named = std.mem.eql(u8, action, "message");
    if (!named and !std.mem.eql(u8, action, "run")) return null;
    const agent = if (named) tool_args.optionalStringArg(args, "agent") orelse return null else null;
    const raw_preview = tool_args.optionalStringArg(args, if (named) "message" else "task") orelse "";
    return .{
        .agent = if (agent) |name| (try text_utils.encodeTerminalSafeInline(arena, name, 64)).bytes else null,
        .preview = try subagentPreview(arena, raw_preview),
    };
}

/// True only for a subagent wait, not text that happens to mention waiting.
pub fn isSubagentWait(alloc: Allocator, tool_name: []const u8, arguments_json: []const u8) Allocator.Error!bool {
    return isSubagentAction(alloc, tool_name, arguments_json, "wait");
}

pub fn isAnonymousSubagentCall(alloc: Allocator, call: ToolCall) Allocator.Error!bool {
    return isSubagentAction(alloc, call.name, call.arguments_json, "run");
}

fn isSubagentAction(alloc: Allocator, tool_name: []const u8, arguments_json: []const u8, expected: []const u8) Allocator.Error!bool {
    if (!std.mem.eql(u8, tool_name, "subagent")) return false;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, arguments_json, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => false,
    };
    defer parsed.deinit();
    const outer = switch (parsed.value) {
        .object => |object| object,
        else => return false,
    };
    const args = if (outer.get("request")) |request| switch (request) {
        .object => |object| object,
        else => return false,
    } else outer;
    const action = tool_args.optionalStringArg(args, "action") orelse return false;
    return std.mem.eql(u8, action, expected);
}

test "anonymous subagent classification ignores previews and accepts wrapped requests" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { args: []const u8, anonymous: bool }{
        .{ .args = "{\"action\":\"run\"}", .anonymous = true },
        .{ .args = "{\"request\":{\"action\":\"\\u0072un\",\"task\":\"**raw task**\"}}", .anonymous = true },
        .{ .args = "{\"action\":\"message\",\"agent\":\"reviewer\"}", .anonymous = false },
        .{ .args = "{\"request\":null,\"action\":\"run\"}", .anonymous = false },
        .{ .args = "{\"action\":7}", .anonymous = false },
        .{ .args = "{", .anonymous = false },
    };
    for (cases) |case| try std.testing.expectEqual(case.anonymous, try isAnonymousSubagentCall(alloc, .{ .id = "call", .name = "subagent", .arguments_json = case.args }));
    try std.testing.expect(!try isAnonymousSubagentCall(alloc, .{ .id = "call", .name = "shell", .arguments_json = "{\"action\":\"run\"}" }));
}

/// Terminal state of a subagent call and the short human reason for a
/// failure or cancellation. The full error stays in the tool result.
pub const SubagentOutcome = struct {
    state: SubagentRowState,
    reason: []const u8 = "",
    /// Terminal-safe structured error code of a failed or cancelled call.
    error_code: []const u8 = "",
    /// A receipt for feedback to existing work, never another child outcome.
    delivery: ?types.SteeringDelivery = null,
    /// The child's answer: the full text of a completed call, or the partial
    /// answer of a cancelled one.
    answer: ?[]const u8 = null,
};

/// Error code of a child the user cancelled from the transcript detail. Only
/// that child stopped; the parent turn kept running.
const user_cancelled_code = "cancelled_by_user";

pub fn isSubagentUserCancelled(output: []const u8) bool {
    return std.mem.find(u8, output, "\"error_code\":\"" ++ user_cancelled_code ++ "\"") != null;
}

/// Slices live in `arena`. Unparseable output with a success status is done;
/// an accepted call whose child still works is running.
pub fn subagentOutcome(arena: Allocator, locale: i18n.Locale, output: []const u8, success: bool) Allocator.Error!SubagentOutcome {
    if (try tool_result_errors.toolPermissionDenialReason(output) != null) {
        return .{ .state = .failed, .reason = messages.text(locale, .permission_denied) };
    }
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, output, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return if (success) .{ .state = .done } else .{ .state = .failed, .reason = messages.text(locale, .failed) },
    };
    if (parsed != .object) return if (success) .{ .state = .done } else .{ .state = .failed, .reason = messages.text(locale, .failed) };
    const object = parsed.object;
    const result = tool_args.optionalStringArg(object, "result");
    const ok = if (object.get("ok")) |value| value == .bool and value.bool else success;
    if (tool_args.optionalStringArg(object, "delivery")) |value| {
        if (std.meta.stringToEnum(types.SteeringDelivery, value)) |delivery| {
            const receipt_ok = object.get("ok");
            if (receipt_ok != null and receipt_ok.? == .bool and receipt_ok.?.bool == (delivery != .not_applied)) {
                return .{ .state = if (delivery == .not_applied) .failed else .done, .delivery = delivery };
            }
        }
    }
    const pending = if (object.get("pending")) |value| value == .bool and value.bool else false;
    if (ok and pending and success) return .{ .state = .running };
    if (ok) return .{ .state = .done, .answer = result };
    const code = tool_args.optionalStringArg(object, "error_code") orelse "";
    var outcome = try subagentFailure(arena, locale, code, result);
    if (code.len > 0) outcome.error_code = (try text_utils.encodeTerminalSafeInline(arena, code, 64)).bytes;
    if (outcome.state == .cancelled) if (result) |text| {
        const marker = "Partial result:\n";
        if (std.mem.find(u8, text, marker)) |start| outcome.answer = text[start + marker.len ..];
    };
    return outcome;
}

/// State and human reason for a structured subagent error `code`; `result`
/// is the call's result text, used by codes whose reason quotes it.
pub fn subagentFailure(arena: Allocator, locale: i18n.Locale, code: []const u8, result: ?[]const u8) Allocator.Error!SubagentOutcome {
    const Mapping = struct { code: []const u8, state: SubagentRowState = .failed, reason: []const u8 };
    const mappings = [_]Mapping{
        .{ .code = user_cancelled_code, .state = .cancelled, .reason = messages.text(locale, .cancelled_by_you) },
        .{ .code = "child_cancelled", .state = .cancelled, .reason = messages.text(locale, .cancelled) },
        .{ .code = "child_interrupted", .state = .cancelled, .reason = messages.text(locale, .interrupted) },
        .{ .code = "missing_field", .reason = messages.text(locale, .invalid_missing_field) },
        .{ .code = "invalid_field_type", .reason = messages.text(locale, .invalid_field_type) },
        .{ .code = "invalid_enum", .reason = messages.text(locale, .invalid_action) },
        .{ .code = "invalid_json", .reason = messages.text(locale, .invalid_json) },
        .{ .code = "invalid_task", .reason = messages.text(locale, .invalid_task) },
        .{ .code = "invalid_message", .reason = messages.text(locale, .invalid_message) },
        .{ .code = "invalid_instructions", .reason = messages.text(locale, .invalid_instructions) },
        .{ .code = "invalid_effort", .reason = messages.text(locale, .invalid_effort) },
        .{ .code = "invalid_model", .reason = messages.text(locale, .invalid_model) },
        .{ .code = "invalid_agent", .reason = messages.text(locale, .invalid_agent) },
        .{ .code = "invalid_memorial", .reason = switch (locale) {
            .en => "Memorial fields must be short, nonblank single lines (24/48/24 Unicode scalars)",
            .zh => "自述须为非空单行短句（24/48/24 个 Unicode 标量）",
            .ja => "自述は空白以外の短い1行（24/48/24 Unicodeスカラー）で入力してください",
        } },
        .{ .code = "child_not_persistent", .reason = messages.text(locale, .child_not_persistent) },
        .{ .code = "child_unavailable", .reason = messages.text(locale, .child_unavailable) },
        .{ .code = "child_finished", .reason = switch (locale) {
            .en => "Child permanently finished; derive a NEW child with fork/use",
            .zh => "子代理已永久终结；请用 fork/use 派生新身份",
            .ja => "子エージェントは終了済みです。fork/use で新しい個体を作成してください",
        } },
        .{ .code = "child_busy", .reason = messages.text(locale, .child_busy) },
        .{ .code = "unknown_model", .reason = messages.text(locale, .unknown_model) },
        .{ .code = "ambiguous_model", .reason = messages.text(locale, .ambiguous_model) },
        .{ .code = "child_result_unavailable", .reason = messages.text(locale, .child_result_unavailable) },
        .{ .code = "feedback_not_applied", .reason = messages.text(locale, .feedback_not_applied) },
        .{ .code = "operation_conflict", .reason = messages.text(locale, .operation_conflict) },
        .{ .code = "feedback_capacity", .reason = messages.text(locale, .feedback_capacity) },
        .{ .code = "caller_unavailable", .reason = messages.text(locale, .caller_unavailable) },
        .{ .code = "state_unavailable", .reason = messages.text(locale, .state_unavailable) },
        .{ .code = "host_unavailable", .reason = messages.text(locale, .host_unavailable) },
        .{ .code = "host_failure", .reason = messages.text(locale, .host_failure) },
        .{ .code = "override_after_create", .reason = messages.text(locale, .override_after_create) },
    };
    if (std.mem.eql(u8, code, "unknown_field")) {
        const field = result orelse return .{ .state = .failed, .reason = messages.text(locale, .invalid_unknown_field) };
        return .{ .state = .failed, .reason = try allocMessage(arena, locale, .invalid_arguments, .{
            (try text_utils.encodeTerminalSafeInline(arena, field, 80)).bytes,
        }) };
    }
    if (std.mem.eql(u8, code, "child_failed")) {
        // `Subagent failed: <cause>. Earlier tool calls may ...`
        const text = result orelse return .{ .state = .failed, .reason = messages.text(locale, .child_failed) };
        const prefix = "Subagent failed: ";
        const body = if (std.mem.startsWith(u8, text, prefix)) text[prefix.len..] else text;
        const end = std.mem.find(u8, body, ". Earlier") orelse std.mem.findScalar(u8, body, '\n') orelse body.len;
        const cause = (try text_utils.encodeTerminalSafeInline(arena, body[0..end], 120)).bytes;
        return .{ .state = .failed, .reason = try allocMessage(arena, locale, .child_failed_reason, .{cause}) };
    }
    for (mappings) |mapping| {
        if (std.mem.eql(u8, code, mapping.code)) return .{ .state = mapping.state, .reason = mapping.reason };
    }
    if (code.len == 0) return .{ .state = .failed, .reason = messages.text(locale, .failed) };
    const spaced = try arena.dupe(u8, (try text_utils.encodeTerminalSafeInline(arena, code, 64)).bytes);
    std.mem.replaceScalar(u8, spaced, '_', ' ');
    return .{ .state = .failed, .reason = spaced };
}

/// Separates the name, preview, and metadata columns of a subagent row, and
/// each metadata item from the next.
pub const subagent_row_gap = "  ";

/// Canonical inline row text: `● <glyph> <name>  <preview>  <meta>  <meta>`.
/// The leading `●` is the shared lifecycle marker the transcript strips; the
/// transcript re-fits the columns to the terminal width at paint time.
pub fn formatSubagentRow(
    alloc: Allocator,
    state: SubagentRowState,
    name: []const u8,
    preview: []const u8,
    meta: []const []const u8,
) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    out.writer.print("● {s} {s}", .{ state.glyph(), name }) catch return error.OutOfMemory;
    out.writer.print(subagent_row_gap ++ "{s}", .{preview}) catch return error.OutOfMemory;
    for (meta) |item| {
        if (item.len == 0) continue;
        out.writer.writeAll(subagent_row_gap) catch return error.OutOfMemory;
        out.writer.writeAll(item) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// `m:ss`, or `h:mm:ss` past an hour.
pub fn formatSubagentElapsed(buf: []u8, elapsed_ms: u64) []const u8 {
    const seconds = elapsed_ms / 1000;
    if (seconds >= 3600) return std.fmt.bufPrint(buf, "{d}:{d:0>2}:{d:0>2}", .{ seconds / 3600, (seconds / 60) % 60, seconds % 60 }) catch "";
    return std.fmt.bufPrint(buf, "{d}:{d:0>2}", .{ seconds / 60, seconds % 60 }) catch "";
}

const max_answer_preview_lines = 3;

/// Appends the answer preview under the row: at most three non-blank lines,
/// as plain text, after a `  ⎿ ` rail, then `… +N lines` when longer.
fn writeAnswerPreview(arena: Allocator, locale: i18n.Locale, out: *std.Io.Writer, answer: []const u8) Allocator.Error!void {
    var lines = std.mem.splitScalar(u8, answer, '\n');
    var shown: usize = 0;
    var total: usize = 0;
    while (lines.next()) |raw| {
        const line = try markdownLinePlain(arena, raw);
        if (line.len == 0) continue;
        total += 1;
        if (shown == max_answer_preview_lines) continue;
        const safe = try text_utils.encodeTerminalSafeInline(arena, line, 240);
        out.print("\n{s}{s}", .{ if (shown == 0) "  ⎿ " else "    ", safe.bytes }) catch return error.OutOfMemory;
        shown += 1;
    }
    if (total > shown) messages.format(out, locale, .more_lines, .{ total - shown, if (locale != .en or total - shown == 1) "" else "s" }) catch return error.OutOfMemory;
}

/// One Markdown source line as preview text: heading and quote markers
/// dropped, list bullets as `- `, emphasis and code-span markers removed.
/// Empty for a blank or rule-only line.
fn markdownLinePlain(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    var line = std.mem.trim(u8, raw, " \t\r");
    while (std.mem.startsWith(u8, line, ">")) line = std.mem.trimStart(u8, line[1..], " \t");
    if (line.len > 0 and line[0] == '#') {
        const hashes = std.mem.findNone(u8, line, "#") orelse line.len;
        if (hashes <= 6 and (hashes == line.len or line[hashes] == ' ')) line = std.mem.trim(u8, line[hashes..], " \t#");
    }
    if (line.len >= 3 and std.mem.findNone(u8, line, "-*_ ") == null) return "";
    var bullet = false;
    if (line.len >= 2 and (line[0] == '-' or line[0] == '*' or line[0] == '+') and line[1] == ' ') {
        bullet = true;
        line = std.mem.trimStart(u8, line[2..], " \t");
    }
    var out: std.ArrayList(u8) = .empty;
    if (bullet) try out.appendSlice(arena, "- ");
    var index: usize = 0;
    while (index < line.len) : (index += 1) {
        const byte = line[index];
        if (byte == '`' or byte == '*') continue;
        if (byte == '_' and index + 1 < line.len and line[index + 1] == '_') {
            index += 1;
            continue;
        }
        try out.append(arena, byte);
    }
    return std.mem.trim(u8, out.items, " \t");
}

/// The settled row of a subagent call, from its model-facing output, plus the
/// answer preview. Feedback receipts and non-subagent calls return null.
pub fn subagentTerminalRow(
    alloc: Allocator,
    locale: i18n.Locale,
    call: ToolCall,
    output: []const u8,
    success: bool,
    run_ordinal: u32,
) Allocator.Error!?[]u8 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try subagentRequest(arena, call) orelse return null;
    if (std.mem.find(u8, output, "\"delivery\":") != null) return null;
    var name_buf: [32]u8 = undefined;
    const name = subagentDisplayName(&name_buf, locale, request.agent, run_ordinal);
    const outcome = try subagentOutcome(arena, locale, output, success);
    switch (outcome.state) {
        .done => {},
        .running => return try formatSubagentRow(alloc, .done, name, request.preview, &.{messages.text(locale, .started_in_background)}),
        .failed, .cancelled => return try formatSubagentRow(alloc, outcome.state, name, request.preview, &.{outcome.reason}),
    }
    const row = try formatSubagentRow(arena, .done, name, request.preview, &.{});
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    out.writer.writeAll(row) catch return error.OutOfMemory;
    if (outcome.answer) |answer| try writeAnswerPreview(arena, locale, &out.writer, answer);
    return out.toOwnedSlice() catch error.OutOfMemory;
}

test "tool presentation subagent answer preview is plain text" {
    const alloc = std.testing.allocator;
    const call: ToolCall = .{ .id = "c1", .name = "subagent", .arguments_json = "{\"request\":{\"action\":\"run\",\"task\":\"Read notes\"}}" };
    const row = (try subagentTerminalRow(alloc, .en, call, "{\"ok\":true,\"result\":\"# Notes\\n\\n**FIRST** from `notes.txt`\\n\\n* one _x_\\n---\\n> two\\n\",\"error_code\":null}", true, 1)).?;
    defer alloc.free(row);
    try std.testing.expectEqualStrings("● ✓ agent 1  Read notes\n  ⎿ Notes\n    FIRST from notes.txt\n    - one _x_\n    … +1 line", row);
}

fn subagentPreview(alloc: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var buffer: [124]u8 = undefined;
    var len: usize = 0;
    var pending_space = false;
    // Bound scanning even when a large request contains only whitespace.
    const source = raw[0..text_utils.utf8BackwardBoundary(raw, @min(raw.len, 16 * 1024))];
    for (source) |byte| {
        if (std.ascii.isWhitespace(byte)) {
            pending_space = len > 0;
            continue;
        }
        if (pending_space) {
            buffer[len] = ' ';
            len += 1;
            pending_space = false;
        }
        if (len == buffer.len) break;
        buffer[len] = byte;
        len += 1;
        if (len == buffer.len) break;
    }
    const encoded = try text_utils.encodeTerminalSafe(alloc, buffer[0..len], 120);
    return encoded.bytes;
}

pub fn subagentStatusLine(alloc: Allocator, locale: i18n.Locale, call: ToolCall, output: []const u8) Allocator.Error!?[]u8 {
    if (!std.mem.eql(u8, call.name, "subagent")) return null;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, output, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    if (tool_args.optionalStringArg(parsed.value.object, "delivery")) |value| {
        const delivery = std.meta.stringToEnum(types.SteeringDelivery, value) orelse return null;
        const ok = parsed.value.object.get("ok") orelse return null;
        if (ok != .bool or ok.bool != (delivery != .not_applied)) return null;
        return formatSubagentPlainAction(alloc, locale, call, .{ .feedback = delivery });
    }
    const pending = parsed.value.object.get("pending") orelse return null;
    if (pending != .bool or !pending.bool) return null;
    const ok = parsed.value.object.get("ok") orelse return null;
    if (ok != .bool or !ok.bool) return null;
    return formatSubagentPlainAction(alloc, locale, call, .pending);
}

/// `.feedback` for a structured delivery receipt (a message to a child's
/// running work, not new work), `.settled` otherwise. Matches the receipts
/// `subagentStatusLine` labels as feedback.
pub fn subagentResultKind(alloc: Allocator, call: ToolCall, output: []const u8) Allocator.Error!types.SubagentResult {
    if (!std.mem.eql(u8, call.name, "subagent")) return .settled;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, output, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => .settled,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return .settled;
    const value = tool_args.optionalStringArg(parsed.value.object, "delivery") orelse return .settled;
    const delivery = std.meta.stringToEnum(types.SteeringDelivery, value) orelse return .settled;
    const ok = parsed.value.object.get("ok") orelse return .settled;
    if (ok != .bool or ok.bool != (delivery != .not_applied)) return .settled;
    return .feedback;
}

/// Only structured child terminal failures change the failure label.
pub fn subagentFailureLabel(alloc: Allocator, locale: i18n.Locale, call: ToolCall, output: []const u8) Allocator.Error![]const u8 {
    if (!std.mem.eql(u8, call.name, "subagent")) return messages.text(locale, .failed_label);
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, output, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => messages.text(locale, .failed_label),
    };
    defer parsed.deinit();
    if (parsed.value != .object) return messages.text(locale, .failed_label);
    const ok = parsed.value.object.get("ok") orelse return messages.text(locale, .failed_label);
    if (ok != .bool or ok.bool) return messages.text(locale, .failed_label);
    const code = tool_args.optionalStringArg(parsed.value.object, "error_code") orelse return messages.text(locale, .failed_label);
    if (std.mem.eql(u8, code, "child_busy")) return messages.text(locale, .busy_label);
    for ([_][]const u8{ "feedback_capacity", "operation_conflict", "override_after_create" }) |rejection| {
        if (std.mem.eql(u8, code, rejection)) return messages.text(locale, .message_not_sent_to);
    }
    return if (std.mem.eql(u8, code, "child_cancelled") or std.mem.eql(u8, code, "child_interrupted")) messages.text(locale, .interrupted_label) else messages.text(locale, .failed_label);
}

test "subagent rows project request identity state and bounded safe previews" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { args: []const u8, state: SubagentActionState, label: []const u8, detail: []const u8 }{
        .{ .args = "{\"request\":{\"action\":\"run\",\"task\":\" Check\\n cancellation\\tcleanup \"}}", .state = .active, .label = "agent running", .detail = "Check cancellation cleanup" },
        .{ .args = "{\"action\":\"run\",\"task\":\"Check cleanup\"}", .state = .completed, .label = "agent done", .detail = "Check cleanup" },
        .{ .args = "{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Check replay\",\"instructions\":\"Never display this\"}}", .state = .completed, .label = "reviewer done", .detail = "Check replay" },
        .{ .args = "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Check again\"}", .state = .{ .stopped = "Failed" }, .label = "reviewer failed", .detail = "Check again" },
        .{ .args = "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Check again\"}", .state = .{ .stopped = "Cancelled" }, .label = "reviewer cancelled", .detail = "Check again" },
        .{ .args = "{\"action\":\"run\",\"task\":\"Check again\"}", .state = .{ .stopped = "Denied" }, .label = "Denied agent", .detail = "Check again" },
    };
    for (cases) |case| {
        const action = (try subagentAction(alloc, .en, .{ .id = "child", .name = "subagent", .arguments_json = case.args }, case.state)).?;
        defer action.deinit(alloc);
        try std.testing.expectEqualStrings(case.label, action.label);
        try std.testing.expectEqualStrings(case.detail, action.detail);
    }
    for ([_][]const u8{ "{", "[]", "{\"request\":null}", "{\"action\":\"inspect\"}", "{\"action\":\"message\",\"message\":\"hello\"}" }) |args| {
        try std.testing.expectEqual(@as(?SubagentAction, null), try subagentAction(alloc, .en, .{ .id = "child", .name = "subagent", .arguments_json = args }, .active));
    }
    const unsafe = (try subagentAction(alloc, .en, .{ .id = "child", .name = "subagent", .arguments_json = "{\"action\":\"message\",\"agent\":\"a\\u001b[2J\",\"message\":\"Check 日本語\\u001b[31m\"}" }, .active)).?;
    defer unsafe.deinit(alloc);
    try std.testing.expect(text_utils.isTerminalSafe(unsafe.label));
    try std.testing.expect(text_utils.isTerminalSafe(unsafe.detail));
    try std.testing.expect(std.mem.find(u8, unsafe.detail, "日本語") != null);
    const long = try subagentPreview(alloc, "日本語" ** 100);
    defer alloc.free(long);
    try std.testing.expect(long.len <= 120);
    try std.testing.expect(text_utils.isTerminalSafe(long));
    try std.testing.expect(std.mem.endsWith(u8, long, "..."));
}

test "subagent failure labels trust structured terminal codes only" {
    const alloc = std.testing.allocator;
    const call: ToolCall = .{ .id = "child", .name = "subagent", .arguments_json = "{}" };
    try std.testing.expectEqualStrings("Interrupted", try subagentFailureLabel(alloc, .en, call, "{\"ok\":false,\"error_code\":\"child_interrupted\"}"));
    try std.testing.expectEqualStrings("Interrupted", try subagentFailureLabel(alloc, .en, call, "{\"ok\":false,\"error_code\":\"child_cancelled\"}"));
    for ([_][]const u8{ "child_interrupted", "{", "<tool_result_preview>child_interrupted</tool_result_preview>", "{\"ok\":true,\"error_code\":\"child_interrupted\"}", "{\"ok\":false,\"error_code\":\"child_failed\"}" }) |output| {
        try std.testing.expectEqualStrings("Failed", try subagentFailureLabel(alloc, .en, call, output));
    }
}

test "subagent delivery receipts classify as feedback, not child work" {
    const alloc = std.testing.allocator;
    const call: ToolCall = .{ .id = "feedback", .name = "subagent", .arguments_json = "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"check this\"}" };
    const receipts = [_]struct { output: []const u8, delivery: types.SteeringDelivery }{
        .{ .output = "{\"ok\":true,\"delivery\":\"queued\"}", .delivery = .queued },
        .{ .output = "{\"ok\":true,\"delivery\":\"applied\"}", .delivery = .applied },
        .{ .output = "{\"ok\":false,\"delivery\":\"not_applied\"}", .delivery = .not_applied },
    };
    for (receipts) |receipt| {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const outcome = try subagentOutcome(arena_state.allocator(), .en, receipt.output, receipt.delivery != .not_applied);
        try std.testing.expectEqual(receipt.delivery, outcome.delivery.?);
        try std.testing.expectEqual(if (receipt.delivery == .not_applied) SubagentRowState.failed else .done, outcome.state);
        try std.testing.expectEqual(types.SubagentResult.feedback, try subagentResultKind(alloc, call, receipt.output));
    }
    for ([_][]const u8{ "{\"ok\":false,\"delivery\":\"queued\"}", "{\"ok\":true,\"pending\":true}", "{\"ok\":true,\"result\":\"done\"}", "not json" }) |output| {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const outcome = try subagentOutcome(arena_state.allocator(), .en, output, true);
        try std.testing.expect(outcome.delivery == null);
        try std.testing.expectEqual(types.SubagentResult.settled, try subagentResultKind(alloc, call, output));
    }
}

/// The caller owns the returned plain subagent row.
pub fn formatSubagentPlainAction(alloc: Allocator, locale: i18n.Locale, call: ToolCall, state: SubagentActionState) Allocator.Error!?[]u8 {
    const action = try subagentAction(alloc, locale, call, state) orelse return null;
    defer action.deinit(alloc);
    return try std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ action.label, if (action.detail.len == 0) "" else subagent_row_gap, action.detail });
}

const RunCommandActivity = struct {
    detail: []const u8,
    compatibility_tool: ?*const tool_dispatch.Tool,
};

pub fn isProviderSearchAlias(name: []const u8) bool {
    return std.mem.eql(u8, name, "exa_search") or
        std.mem.eql(u8, name, "perplexity_search") or
        std.mem.eql(u8, name, "parallel_search");
}

fn projectRunCommandActivitySource(
    command: []const u8,
    workspace_root_input: []const u8,
    storage: []u8,
) []const u8 {
    const display_command = stripNoopCurrentDirectoryPrefix(command);
    var workspace_root_end = workspace_root_input.len;
    while (workspace_root_end > 1 and workspace_root_input[workspace_root_end - 1] == '/') {
        workspace_root_end -= 1;
    }
    const workspace_root = workspace_root_input[0..workspace_root_end];
    const can_abbreviate_workspace = workspace_root.len > 1 and workspace_root[0] == '/';
    const source_limit = @min(display_command.len, max_run_command_activity_source_bytes);
    var source_index: usize = 0;
    var projected_len: usize = 0;
    var line_boundary_pending = false;

    while (source_index < source_limit) {
        const byte = display_command[source_index];
        if (byte == '\r' or byte == '\n') {
            line_boundary_pending = true;
            source_index += 1;
            continue;
        }
        if (line_boundary_pending and (byte == ' ' or byte == '\t')) {
            source_index += 1;
            continue;
        }
        if (line_boundary_pending) {
            line_boundary_pending = false;
            if (projected_len > 0) {
                storage[projected_len] = ' ';
                projected_len += 1;
                if (projected_len == storage.len) break;
            }
        }

        if (can_abbreviate_workspace and
            workspace_root.len <= source_limit - source_index and
            workspaceRootMatchesAt(display_command, workspace_root, source_index))
        {
            storage[projected_len] = '.';
            projected_len += 1;
            if (projected_len == storage.len) break;
            source_index += workspace_root.len;
            continue;
        }

        storage[projected_len] = byte;
        projected_len += 1;
        if (projected_len == storage.len) break;
        source_index += 1;
    }

    return storage[0..projected_len];
}

fn stripNoopCurrentDirectoryPrefix(command: []const u8) []const u8 {
    const prefix = "cd . &&";
    if (!std.mem.startsWith(u8, command, prefix)) return command;
    if (command.len == prefix.len or !std.ascii.isWhitespace(command[prefix.len])) return command;

    const remainder = std.mem.trimStart(u8, command[prefix.len..], " \t\r\n");
    return if (remainder.len > 0) remainder else command;
}

fn workspaceRootMatchesAt(command: []const u8, workspace_root: []const u8, index: usize) bool {
    if (!std.mem.startsWith(u8, command[index..], workspace_root)) return false;
    if (index > 0 and isPathTokenByte(command[index - 1])) return false;

    const next_index = index + workspace_root.len;
    if (next_index == command.len) return true;
    return command[next_index] == '/' or !isPathTokenByte(command[next_index]);
}

fn containsUnresolvedAbsolutePath(command: []const u8) bool {
    for (command, 0..) |byte, index| {
        if (byte != '/' or (index > 0 and isPathTokenByte(command[index - 1]))) continue;
        const suffix = command[index..];
        if (std.mem.startsWith(u8, suffix, "/dev/null") and
            (suffix.len == "/dev/null".len or !isPathTokenByte(suffix["/dev/null".len])))
        {
            continue;
        }
        return true;
    }
    return false;
}

fn isPathTokenByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or switch (byte) {
        '/', '-', '.', '_', '~' => true,
        else => false,
    };
}

/// The caller owns the returned allocation and must free it with `alloc`.
pub fn formatRunCommandPermissionLabel(
    alloc: Allocator,
    locale: i18n.Locale,
    command: []const u8,
) ![]const u8 {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();
    const encoded = try text_utils.encodeTerminalSafe(
        scratch,
        command,
        max_run_command_activity_bytes,
    );
    const suffix = try commandApprovalLabelSuffix(scratch, locale, "shell", command);
    return std.fmt.allocPrint(alloc, "shell.run {s}{s}", .{ encoded.bytes, suffix });
}

fn isAdvertisedDynamicMcpName(registry: tool_dispatch.Registry, name: []const u8, advertised: []const []const u8) bool {
    if (registry.lookup(name) != null) return false;
    return collections.containsString(advertised, name);
}

pub fn dynamicMcpToolAvailable(
    registry: tool_dispatch.Registry,
    name: []const u8,
    advertised_dynamic_tool_names: []const []const u8,
    mcp_ctx: ?*anyopaque,
    has_tool: ?tool_mcp_runtime.HasToolFn,
    access: tool_mcp_runtime.Access,
) bool {
    if (!isAdvertisedDynamicMcpName(registry, name, advertised_dynamic_tool_names)) return false;
    const raw_ctx = mcp_ctx orelse return false;
    const has = has_tool orelse return false;
    return has(raw_ctx, name, access);
}

/// Returns a borrowed static label when the call is a captured command.
pub fn runCommandCompletedActionLabel(
    alloc: Allocator,
    locale: i18n.Locale,
    registry: tool_dispatch.Registry,
    call: ToolCall,
) !?[]const u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, call.arguments_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object or !isCapturedCommandCall(registry, call, parsed.value.object)) return null;
    const command = tool_args.optionalStringArg(parsed.value.object, "command") orelse return null;
    return if (try tool_dispatch.matchRunCommandCompatibility(registry, command)) |matched|
        staticLabel(locale, matched.tool.completed_action_label)
    else
        messages.text(locale, .ran);
}

pub fn formatRunCommandActivity(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    call: ToolCall,
) !?RunCommandActivity {
    var scratch_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();

    const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    if (!isCapturedCommandCall(registry, call, args)) return null;
    const command = tool_args.optionalStringArg(args, "command") orelse return null;
    const detail = (try formatRunCommandDetailBounded(
        alloc,
        command,
        workspace_root,
        max_run_command_activity_bytes,
    )) orelse return null;
    return .{
        .detail = detail,
        .compatibility_tool = if (try tool_dispatch.matchRunCommandCompatibility(registry, command)) |matched| matched.tool else null,
    };
}

/// Formats a session launch command with the live terminal display target
/// projection's 120-byte budget, for replayed history where the live session
/// rows no longer exist. Returns null when `workspace_root` is empty and the
/// command contains an unresolved absolute path, matching the historical
/// command display guard; the caller falls back to the raw session id.
/// The caller owns the returned allocation.
pub fn formatHistoricalTerminalDisplayTarget(
    alloc: Allocator,
    command: []const u8,
    workspace_root: []const u8,
) !?[]u8 {
    return formatRunCommandDetailBounded(alloc, command, workspace_root, max_run_command_activity_bytes);
}

pub fn formatRunCommandDetailBounded(
    alloc: Allocator,
    command: []const u8,
    workspace_root: []const u8,
    max_encoded_bytes: usize,
) !?[]u8 {
    if (max_encoded_bytes == 0) return try mem_utils.dupe(alloc, "");
    if (workspace_root.len == 0 and containsUnresolvedAbsolutePath(command)) return null;

    const effective_max = @min(max_encoded_bytes, max_run_command_activity_source_bytes - 1);
    const projected_storage = try alloc.alloc(u8, effective_max + 1);
    defer mem_utils.free(alloc, projected_storage);
    const projected = projectRunCommandActivitySource(command, workspace_root, projected_storage);
    const encoded = try text_utils.encodeTerminalSafe(alloc, projected, effective_max);
    return encoded.bytes;
}

/// The caller owns the returned allocation and must free it with `alloc`.
fn resolveTerminalDisplayTargetFromRows(
    alloc: Allocator,
    locale: i18n.Locale,
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    call: ToolCall,
    rows: []const terminal_ui_projection.Row,
    max_encoded_bytes: usize,
) !?[]const u8 {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const session_id = try terminalDisplayTargetSessionId(
        scratch_state.allocator(),
        registry,
        call,
    ) orelse return null;
    return @as(?[]const u8, try resolveTerminalSessionTargetFromRows(
        alloc,
        locale,
        workspace_root,
        session_id,
        rows,
        max_encoded_bytes,
    ));
}

fn terminalDisplayTargetSessionId(
    scratch: Allocator,
    registry: tool_dispatch.Registry,
    call: ToolCall,
) Allocator.Error!?[]const u8 {
    const spec = registry.lookup(call.name) orelse return null;
    if (spec.executor_kind != .terminal) return null;
    const args = tool_args.parseToolArgsObject(
        scratch,
        call.arguments_json,
    ) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    const presentation = tool_dispatch.presentationForArgs(spec.*, args);
    if (presentation.label_arg_kind != .session_id) return null;
    return tool_args.optionalStringArg(args, "session_id");
}

/// The caller owns the returned allocation and must free it with `alloc`.
fn resolveTerminalSessionTargetFromRows(
    alloc: Allocator,
    locale: i18n.Locale,
    workspace_root: []const u8,
    session_id: []const u8,
    rows: []const terminal_ui_projection.Row,
    max_encoded_bytes: usize,
) ![]const u8 {
    for (rows) |row| {
        if (!std.mem.eql(u8, row.session_id, session_id)) continue;
        if (row.label.len == 0 or std.mem.eql(u8, row.label, session_id)) break;
        return try formatTerminalDisplayTarget(
            alloc,
            workspace_root,
            row.label,
            max_encoded_bytes,
        );
    }

    var encoded = try text_utils.encodeTerminalSafe(
        alloc,
        session_id,
        max_encoded_bytes -| (messages.text(locale, .session).len - "{s}".len),
    );
    defer encoded.deinit(alloc);
    return try allocMessage(alloc, locale, .session, .{encoded.bytes});
}

/// The caller owns the returned allocation and must free it with `alloc`.
pub fn resolveTerminalDisplayTarget(
    alloc: Allocator,
    locale: i18n.Locale,
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    terminal_client: ?*terminal_client_runtime.Runtime,
    managed_executions: ?*managed_execution.Runtime,
    call: ToolCall,
) !?[]const u8 {
    return resolveTerminalDisplayTargetBounded(
        alloc,
        locale,
        registry,
        workspace_root,
        terminal_client,
        managed_executions,
        call,
        max_run_command_activity_bytes,
    );
}

/// Resolves the session launch command at a caller-chosen storage bound. The
/// status line keeps the compact activity bound; the transcript stores the
/// reflow-bound variant so group projection can reclip to the live width.
/// The caller owns the returned allocation and must free it with `alloc`.
pub fn resolveTerminalDisplayTargetBounded(
    alloc: Allocator,
    locale: i18n.Locale,
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    terminal_client: ?*terminal_client_runtime.Runtime,
    managed_executions: ?*managed_execution.Runtime,
    call: ToolCall,
    max_encoded_bytes: usize,
) !?[]const u8 {
    var scratch_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer mem_utils.deinit_arena(scratch_state);
    const session_id = try terminalDisplayTargetSessionId(
        scratch_state.allocator(),
        registry,
        call,
    ) orelse return null;
    if (managed_executions) |executions| {
        if (try executions.captured_command_alloc(alloc, session_id)) |command| {
            defer mem_utils.free(alloc, command);
            if (command.len != 0) return try formatTerminalDisplayTarget(alloc, workspace_root, command, max_encoded_bytes);
        }
    }
    const runtime = terminal_client orelse return @as(?[]const u8, try resolveTerminalSessionTargetFromRows(
        alloc,
        locale,
        workspace_root,
        session_id,
        &.{},
        max_encoded_bytes,
    ));
    var snapshot = try runtime.terminalProjection(std.heap.c_allocator);
    defer snapshot.deinit();
    return @as(?[]const u8, try resolveTerminalSessionTargetFromRows(
        alloc,
        locale,
        workspace_root,
        session_id,
        snapshot.rows,
        max_encoded_bytes,
    ));
}

/// Returns the completed-action label a terminal-session call (interact,
/// stop) will use on its settled status line, or null when the call does not
/// present a session target. Borrows registry storage; no free needed.
pub fn terminalSessionCompletedActionLabel(
    alloc: Allocator,
    locale: i18n.Locale,
    registry: tool_dispatch.Registry,
    call: ToolCall,
) !?[]const u8 {
    const spec = registry.lookup(call.name) orelse return null;
    if (spec.executor_kind != .terminal) return null;
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const args = tool_args.parseToolArgsObject(scratch_state.allocator(), call.arguments_json) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    const presentation = tool_dispatch.presentationForArgs(spec.*, args);
    if (presentation.label_arg_kind != .session_id) return null;
    return staticLabel(locale, presentation.completed_action_label);
}

/// The caller owns the returned allocation and must free it with `alloc`.
fn formatTerminalDisplayTarget(
    alloc: Allocator,
    workspace_root: []const u8,
    raw: []const u8,
    max_encoded_bytes: usize,
) ![]u8 {
    if (max_encoded_bytes == 0) return try mem_utils.dupe(alloc, "");
    const effective_max = @min(max_encoded_bytes, max_run_command_activity_source_bytes - 1);
    const projected_storage = try alloc.alloc(u8, effective_max + 1);
    defer mem_utils.free(alloc, projected_storage);
    const projected = projectRunCommandActivitySource(
        raw,
        workspace_root,
        projected_storage,
    );
    const encoded = try text_utils.encodeTerminalSafe(
        alloc,
        projected,
        effective_max,
    );
    return encoded.bytes;
}

/// Borrows the name from the prepared action without replacing resource labels.
pub fn resolvedSkillName(call: ToolCall, presentation: tool_dispatch.CallPresentation) ?[]const u8 {
    if (presentation.label_arg_kind != .name) return null;
    const selected = call.resolved_skill orelse return null;
    return selected.skill.name;
}

/// The caller owns the returned allocation and must free it with `alloc`.
pub fn formatPlainAction(alloc: Allocator, input: ToolActionInput) ![]const u8 {
    const locale = input.locale;
    const call = input.call;
    if (input.tool_registry.lookup(call.name) != null) {
        if (try formatSubagentPlainAction(alloc, input.locale, call, .active)) |line| return line;
    }
    if (file_mutation_contract.isToolName(call.name)) {
        const spec = input.tool_registry.lookup(call.name) orelse
            return allocMessage(alloc, locale, .working_name, .{call.name});
        return std.fmt.allocPrint(
            alloc,
            "{s} {s}",
            .{ staticLabel(locale, spec.action_label), input.display_target orelse staticLabel(locale, spec.label_arg_default) },
        );
    }

    if (try formatRunCommandActivity(alloc, input.tool_registry, input.workspace_root, call)) |activity| {
        defer mem_utils.free(alloc, activity.detail);
        const action_label = if (activity.compatibility_tool) |tool| staticLabel(locale, tool.action_label) else messages.text(locale, .running_action);
        return std.fmt.allocPrint(alloc, "{s} {s}", .{ action_label, activity.detail });
    }

    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();

    const spec = input.tool_registry.lookup(call.name) orelse {
        if (isProviderSearchAlias(call.name)) {
            const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => allocMessage(alloc, locale, .searching_web, .{}),
            };
            return allocMessage(alloc, locale, .searching_query, .{try formatWebSearchActionDetail(scratch, input.locale, args)});
        }
        if (input.is_available_dynamic_mcp_tool) return std.fmt.allocPrint(alloc, "MCP: {s}", .{call.name});
        return allocMessage(alloc, locale, .working_name, .{call.name});
    };
    const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => allocMessage(alloc, locale, .working_name, .{call.name}),
    };

    const presentation = tool_dispatch.presentationForArgs(spec.*, args);
    if (spec.executor_kind == .web_search) {
        return std.fmt.allocPrint(alloc, "{s} {s}", .{ staticLabel(locale, presentation.action_label), try formatWebSearchActionDetail(scratch, input.locale, args) });
    }
    const value = input.display_target orelse
        resolvedSkillName(call, presentation) orelse
        tool_dispatch.presentationLabelValue(presentation, args) orelse
        staticLabel(locale, presentation.label_arg_default);
    const action = staticLabel(locale, presentation.action_label);
    if (value.len == 0) return mem_utils.dupe(alloc, action);
    return std.fmt.allocPrint(alloc, "{s} {s}", .{ action, value });
}

/// The caller owns the returned allocation and must free it with `alloc`.
pub fn formatPermissionLabel(alloc: Allocator, locale: i18n.Locale, registry: tool_dispatch.Registry, call: ToolCall) ![]const u8 {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();

    if (try runCommandCompatibilitySource(scratch, registry, call)) |source| {
        return std.fmt.allocPrint(alloc, "{s} {s}", .{ source.tool.name, source.command });
    }
    const args = tool_args.parseToolArgsObject(scratch, call.arguments_json) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => mem_utils.dupe(alloc, call.name),
    };
    if (isCapturedCommandCall(registry, call, args)) {
        const command = tool_args.optionalStringArg(args, "command") orelse
            return try mem_utils.dupe(alloc, call.name);
        return formatRunCommandPermissionLabel(alloc, locale, command);
    }
    const spec = registry.lookup(call.name) orelse return try mem_utils.dupe(alloc, call.name);
    if (file_mutation_contract.isToolName(call.name)) {
        return std.fmt.allocPrint(
            alloc,
            "{s} {s}",
            .{ call.name, staticLabel(locale, spec.label_arg_default) },
        );
    }
    const presentation = tool_dispatch.presentationForArgs(spec.*, args);
    const value = tool_dispatch.presentationLabelValue(presentation, args) orelse return try mem_utils.dupe(alloc, call.name);

    if (presentation.label_arg_kind == .command) {
        const suffix = try commandApprovalLabelSuffix(scratch, locale, call.name, value);
        if (tool_args.optionalStringArg(args, "cwd")) |cwd| {
            return std.fmt.allocPrint(alloc, "{s} {s} @ {s}{s}", .{ call.name, value, cwd, suffix });
        }
        return std.fmt.allocPrint(alloc, "{s} {s}{s}", .{ call.name, value, suffix });
    }
    if (std.mem.eql(u8, call.name, "read_file") and presentation.label_arg_kind == .query) {
        var query_label: [160]u8 = undefined;
        return std.fmt.allocPrint(alloc, "{s} {s}", .{ call.name, text_utils.clippedLabel(&query_label, value, 120) });
    }

    return std.fmt.allocPrint(alloc, "{s} {s}", .{ call.name, value });
}

/// The caller owns the returned allocation and must free it with `alloc`.
pub fn formatWebSearchActionDetail(alloc: Allocator, locale: i18n.Locale, args: std.json.ObjectMap) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    var label_buf: [160]u8 = undefined;
    const query = tool_args.optionalStringArg(args, "query") orelse messages.text(locale, .web);
    try out.writer.writeAll(text_utils.clippedLabel(&label_buf, query, 120));
    try appendWebSearchDomains(&out.writer, messages.text(locale, .allowed), args.get("allowed_domains"));
    try appendWebSearchDomains(&out.writer, messages.text(locale, .blocked), args.get("blocked_domains"));
    return try out.toOwnedSlice();
}

/// The caller owns the returned allocation and must free it with `alloc`.
pub fn formatWebSearchProgressPlain(alloc: Allocator, locale: i18n.Locale, progress: types.WebSearchProgress) ![]u8 {
    var query_buf: [160]u8 = undefined;
    return switch (progress) {
        .query_started => |query| allocMessage(
            alloc,
            locale,
            .searching_query,
            .{text_utils.clippedLabel(&query_buf, query, 120)},
        ),
        .results_received => |entry| allocMessage(
            alloc,
            locale,
            .search_results,
            .{ entry.result_count, if (locale != .en or entry.result_count == 1) "" else "s", text_utils.clippedLabel(&query_buf, entry.query, 120) },
        ),
    };
}

/// The caller owns the returned allocation and must free it with `alloc`.
pub fn formatWebFetchProgressPlain(alloc: Allocator, locale: i18n.Locale, progress: types.WebFetchProgress) ![]u8 {
    var url_buf: [types.WebFetchCompletion.max_url_len]u8 = undefined;
    return switch (progress) {
        .fetching => |url| allocMessage(alloc, locale, .fetching_url, .{text_utils.clippedLabel(&url_buf, url, 96)}),
        .converting => |url| allocMessage(alloc, locale, .converting_url, .{text_utils.clippedLabel(&url_buf, url, 96)}),
    };
}

/// The caller owns the styled human progress line.
pub fn formatWebSearchProgress(alloc: Allocator, locale: i18n.Locale, progress: types.WebSearchProgress) ![]u8 {
    var query_buf: [160]u8 = undefined;
    return switch (progress) {
        .query_started => |query| std.fmt.allocPrint(
            alloc,
            "● {s}\x1b[0m {s}{s}\x1b[0m",
            .{ messages.text(locale, .searching), shared_theme.current().tool_stdout_style, text_utils.clippedLabel(&query_buf, query, 120) },
        ),
        .results_received => |entry| allocMessage(
            alloc,
            locale,
            .found_results_styled,
            .{ entry.result_count, if (locale != .en or entry.result_count == 1) "" else "s", shared_theme.current().tool_stdout_style, text_utils.clippedLabel(&query_buf, entry.query, 120) },
        ),
    };
}

/// The caller owns the styled human progress line.
pub fn formatWebFetchProgress(alloc: Allocator, locale: i18n.Locale, progress: types.WebFetchProgress) ![]u8 {
    var url_buf: [types.WebFetchCompletion.max_url_len]u8 = undefined;
    return switch (progress) {
        .fetching => |url| std.fmt.allocPrint(
            alloc,
            "● {s}\x1b[0m {s}{s}\x1b[0m",
            .{ messages.text(locale, .fetching), shared_theme.current().tool_stdout_style, text_utils.clippedLabel(&url_buf, url, 120) },
        ),
        .converting => |url| std.fmt.allocPrint(
            alloc,
            "● {s}\x1b[0m {s}{s}\x1b[0m",
            .{ messages.text(locale, .converting), shared_theme.current().tool_stdout_style, text_utils.clippedLabel(&url_buf, url, 120) },
        ),
    };
}

fn appendWebSearchDomains(writer: *std.Io.Writer, label: []const u8, value: ?std.json.Value) !void {
    const array = value orelse return;
    if (array != .array or array.array.items.len == 0) return;
    try writer.print(" | {s}: ", .{label});
    var domain_buf: [64]u8 = undefined;
    const shown = @min(array.array.items.len, 3);
    for (array.array.items[0..shown], 0..) |item, index| {
        if (index > 0) try writer.writeAll(", ");
        if (item != .string) {
            try writer.writeAll("?");
            continue;
        }
        try writer.writeAll(text_utils.clippedLabel(&domain_buf, item.string, 48));
    }
    if (array.array.items.len > shown) try writer.print(" +{d}", .{array.array.items.len - shown});
}

fn commandApprovalLabelSuffix(alloc: Allocator, locale: i18n.Locale, tool_name: []const u8, command: []const u8) ![]const u8 {
    if (!std.mem.eql(u8, tool_name, "shell")) return "";
    const risk = command_policy.command_risk_note_for(command);
    const safer = command_policy.command_safer_alternative_for(command);
    const risk_text = if (risk) |note| staticLabel(locale, stripNotePrefix(note)) else null;
    if (risk_text) |note| {
        if (safer) |alternative| {
            return allocMessage(alloc, locale, .risk_safer, .{ note, staticLabel(locale, alternative) });
        }
        return allocMessage(alloc, locale, .risk, .{note});
    }
    if (safer) |alternative| {
        return std.fmt.allocPrint(alloc, " ({s})", .{staticLabel(locale, alternative)});
    }
    return "";
}

fn stripNotePrefix(note: []const u8) []const u8 {
    const prefix = "note: ";
    if (std.mem.startsWith(u8, note, prefix)) return note[prefix.len..];
    return note;
}

const RunCommandCompatibilitySource = struct {
    tool: *const tool_dispatch.Tool,
    command: []const u8,
};

fn runCommandCompatibilitySource(
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    call: ToolCall,
) !?RunCommandCompatibilitySource {
    const args = tool_args.parseToolArgsObject(alloc, call.arguments_json) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    if (!isCapturedCommandCall(registry, call, args)) return null;
    const command = tool_args.optionalStringArg(args, "command") orelse return null;
    const matched = (try tool_dispatch.matchRunCommandCompatibility(registry, command)) orelse return null;
    return .{ .tool = matched.tool, .command = command };
}

fn isCapturedCommandCall(
    registry: tool_dispatch.Registry,
    call: ToolCall,
    args: std.json.ObjectMap,
) bool {
    const tool = registry.lookup(call.name) orelse return false;
    if (tool.executor_kind == .run_command) return true;
    const expected = tool.captured_command_action orelse return false;
    const action = tool_args.optionalStringArg(args, "action") orelse
        (if (args.get("command") != null and args.get("session_id") == null) "run" else return false);
    return std.mem.eql(u8, action, expected);
}

const test_web_search = test_builtin_tools.web_search;

const test_tools = [_]tool_dispatch.Tool{
    test_web_search,
    test_builtin_tools.shell,
};
const test_tool_registry = tool_dispatch.Registry{ .tools = test_tools[0..] };

fn shellRunArgs(alloc: Allocator, command: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{{\"action\":\"run\",\"command\":{f}}}", .{std.json.fmt(command, .{})});
}

test "shell run activity projects display text from the command" {
    const alloc = std.testing.allocator;
    const workspace = "/Users/example/workspace/";
    const cases = [_]struct {
        command: []const u8,
        workspace_root: []const u8 = "",
        expected: []const u8,
    }{
        .{ .command = "cat <<'EOF'\nline one\nEOF", .expected = "cat <<'EOF' line one EOF" },
        .{ .command = "\r\n\tprintf first\r\n    printf  second\r\t\n", .expected = "printf first printf  second" },
        .{ .command = "printf  'literal \\x0a'", .expected = "printf  'literal \\x0a'" },
        .{ .command = "printf \x07", .expected = "printf \\x07" },
        .{ .command = "cd /Users/example/workspace/packages/cli && pwd", .workspace_root = workspace, .expected = "cd ./packages/cli && pwd" },
        .{ .command = "printf '/Users/example/workspace'", .workspace_root = workspace, .expected = "printf '.'" },
        .{ .command = "printf /Users/example/workspace /Users/example/workspace/src", .workspace_root = workspace, .expected = "printf . ./src" },
        .{ .command = "cd /Users/example/workspace-other && pwd", .workspace_root = workspace, .expected = "cd /Users/example/workspace-other && pwd" },
        .{ .command = "cd /prefix/Users/example/workspace && pwd", .workspace_root = workspace, .expected = "cd /prefix/Users/example/workspace && pwd" },
        .{ .command = "cd . && zig build", .expected = "zig build" },
        .{ .command = "cd . &&\n  zig build test", .expected = "zig build test" },
        .{ .command = "cd ./packages && pwd", .expected = "cd ./packages && pwd" },
        .{ .command = "cd . || pwd", .expected = "cd . || pwd" },
        .{ .command = "printf 'cd . && pwd'", .expected = "printf 'cd . && pwd'" },
        .{ .command = "cd . &&", .expected = "cd . &&" },
    };

    for (cases) |case| {
        const arguments_json = try shellRunArgs(alloc, case.command);
        defer alloc.free(arguments_json);
        const activity = (try formatRunCommandActivity(alloc, test_tool_registry, case.workspace_root, .{
            .id = "projected_command",
            .name = "shell",
            .arguments_json = arguments_json,
        })) orelse return error.TestExpectedEqual;
        defer alloc.free(activity.detail);
        try std.testing.expectEqualStrings(case.expected, activity.detail);
    }

    const permission_args = try shellRunArgs(alloc, "cd /Users/example/workspace/packages/cli && pwd");
    defer alloc.free(permission_args);
    const permission = try formatPermissionLabel(alloc, .en, test_tool_registry, .{
        .id = "raw_workspace_command",
        .name = "shell",
        .arguments_json = permission_args,
    });
    defer alloc.free(permission);
    try std.testing.expectEqualStrings(
        "shell.run cd /Users/example/workspace/packages/cli && pwd",
        permission,
    );
}

test "run command detail uses the caller bound without changing activity labels" {
    const alloc = std.testing.allocator;
    const command = "printf " ++ ("alpha-beta-gamma-delta-" ** 8);
    const arguments_json = try shellRunArgs(alloc, command);
    defer alloc.free(arguments_json);

    const detail = (try formatRunCommandDetailBounded(
        alloc,
        command,
        "",
        max_run_command_reflow_bytes,
    )) orelse return error.TestExpectedEqual;
    defer alloc.free(detail);
    try std.testing.expectEqualStrings(command, detail);

    const bounded = (try formatRunCommandDetailBounded(alloc, command, "", 80)) orelse
        return error.TestExpectedEqual;
    defer alloc.free(bounded);
    try std.testing.expect(bounded.len <= 80);
    try std.testing.expect(std.mem.endsWith(u8, bounded, "..."));

    const activity = (try formatRunCommandActivity(alloc, test_tool_registry, "", .{
        .id = "bounded_activity",
        .name = "shell",
        .arguments_json = arguments_json,
    })) orelse return error.TestExpectedEqual;
    defer alloc.free(activity.detail);
    try std.testing.expect(activity.detail.len <= max_run_command_activity_bytes);
    try std.testing.expect(std.mem.endsWith(u8, activity.detail, "..."));

    const hidden_workspace_path = "printf " ++ ("prefix-" ** 20) ++ " /Users/example/workspace/file";
    try std.testing.expectEqual(
        @as(?[]u8, null),
        try formatRunCommandDetailBounded(
            alloc,
            hidden_workspace_path,
            "",
            max_run_command_reflow_bytes,
        ),
    );
}

// Label clipping bounds width; it does not normalize line breaks.
test "web search action detail bounds long queries and retains domain constraints" {
    const alloc = std.testing.allocator;
    const label = try formatPlainAction(alloc, .{
        .locale = .en,
        .tool_registry = test_tool_registry,
        .call = .{
            .id = "call_search",
            .name = "web_search",
            .arguments_json = "{\"query\":\"" ++ ("current Zig release " ** 200) ++ "\",\"blocked_domains\":[\"spam.example\",\"ads.example\"]}",
        },
    });
    defer alloc.free(label);
    try std.testing.expect(std.mem.startsWith(u8, label, test_web_search.action_label));
    try std.testing.expect(label.len <= 256);
    try std.testing.expect(std.unicode.utf8ValidateSlice(label));
    try std.testing.expect(std.mem.find(u8, label, "current Zig release") != null);
    try std.testing.expect(std.mem.find(u8, label, "spam.example") != null);
    try std.testing.expect(std.mem.find(u8, label, "ads.example") != null);
}

test "tool presentation bounds a large multiline run command activity" {
    const alloc = std.testing.allocator;
    const arguments_json = "{\"action\":\"run\",\"command\":\"" ++ ("é\\r\\n" ** 20_000) ++ "\"}";
    const label = try formatPlainAction(alloc, .{
        .tool_registry = test_tool_registry,
        .call = .{
            .id = "large_command",
            .name = "shell",
            .arguments_json = arguments_json,
        },
    });
    defer alloc.free(label);

    try std.testing.expect(label.len <= 128);
    try std.testing.expect(std.mem.findScalar(u8, label, '\r') == null);
    try std.testing.expect(std.mem.findScalar(u8, label, '\n') == null);
    try std.testing.expect(std.mem.find(u8, label, "\\x0a") == null);
    try std.testing.expect(std.mem.find(u8, label, "\\x0d") == null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(label));
    try std.testing.expect(std.mem.endsWith(u8, label, "..."));
}

test "captured display target uses retained command without consuming output" {
    try test_tier.requireSlow();
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(std.testing.allocator);
    defer lease_home.deinit(std.testing.allocator);
    if (comptime builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "captured command execution is unavailable on WASI");
    const alloc = std.testing.allocator;
    var executions = managed_execution.Runtime.init(alloc);
    defer executions.deinit();
    const command = "printf LABEL";
    const admission = @import("../permissions/command_admission.zig");
    var started = try executions.startCaptured(alloc, .{
        .execution_id = "shell-label",
        .command = command,
        .cwd = lease_home.root,
        .environment = .legacy,
        .authority = .{ .shell_allowed = .{
            .fingerprint = .init(admission.CommandContext{
                .command = command,
                .resolved_cwd = lease_home.root,
                .target_os = builtin.os.tag,
                .environment = .legacy,
            }),
            .source = .yolo,
        } },
        .max_output_bytes = 4096,
        .timeout_ms = 2_000,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    });
    defer started.deinit(alloc);
    try executions.commitDelivery(started.snapshot.execution_id, started.reservation_id);
    const call = ToolCall{
        .id = "observe",
        .name = "shell",
        .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-label\"}",
    };
    const target = (try resolveTerminalDisplayTarget(alloc, .en, test_tool_registry, lease_home.root, null, &executions, call)).?;
    defer alloc.free(target);
    try std.testing.expectEqualStrings(command, target);
    const label = try formatPlainAction(alloc, .{
        .tool_registry = test_tool_registry,
        .call = call,
        .display_target = target,
    });
    defer alloc.free(label);
    try std.testing.expectEqualStrings("Waiting for printf LABEL", label);

    var completed = try executions.wait(alloc, "shell-label", 2_000, null);
    defer completed.deinit(alloc);
    try std.testing.expectEqualStrings("LABEL", completed.snapshot.output_delta);
    try executions.commitDelivery(completed.snapshot.execution_id, completed.reservation_id);
    const retained = (try resolveTerminalDisplayTarget(alloc, .en, test_tool_registry, lease_home.root, null, &executions, call)).?;
    defer alloc.free(retained);
    try std.testing.expectEqualStrings(command, retained);
    try std.testing.expectEqualStrings(command, target);

    const missing = (try resolveTerminalDisplayTarget(alloc, .en, test_tool_registry, lease_home.root, null, &executions, .{
        .id = "missing",
        .name = "shell",
        .arguments_json = "{\"action\":\"stop\",\"session_id\":\"shell-missing\"}",
    })).?;
    defer alloc.free(missing);
    try std.testing.expectEqualStrings("session shell-missing", missing);
}

test "terminal display target bounds and sanitizes command metadata" {
    const alloc = std.testing.allocator;
    const target = try formatTerminalDisplayTarget(alloc, "/tmp/workspace", "/tmp/workspace/build\n\x1b[31m" ++ ("é" ** 120), max_run_command_activity_bytes);
    defer alloc.free(target);
    try std.testing.expect(std.mem.startsWith(u8, target, "./build "));
    try std.testing.expect(target.len <= max_run_command_activity_bytes);
    try std.testing.expect(std.mem.findScalar(u8, target, '\x1b') == null);
    try std.testing.expect(std.mem.findScalar(u8, target, '\n') == null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(target));
    try std.testing.expect(std.mem.endsWith(u8, target, "..."));
}

test "terminal display target is call-local across a cold inspect projection update" {
    const alloc = std.testing.allocator;
    const session_id = "terminal-cold-session";
    const facts = terminal_contracts.SessionFacts{
        .session_id = session_id,
        .lifecycle = .running,
        .attention = .{},
        .backend = .native,
        .output_cursor = .{ .segment = 1, .offset = 0 },
        .screen_recovery = .{ .unavailable = .missing },
    };
    var projection: terminal_ui_projection.Store = .{};
    defer projection.deinit(alloc);
    try projection.observe(
        alloc,
        .{ .list = .{} },
        .{ .success = .{ .list = .{ .sessions = &.{facts} } } },
    );

    const inspect_call = ToolCall{
        .id = "interact",
        .name = "shell",
        .arguments_json = "{\"action\":\"interact\",\"session_id\":\"terminal-cold-session\"}",
    };
    var cold_snapshot = try projection.snapshot(alloc);
    const current_target = try resolveTerminalDisplayTargetFromRows(
        alloc,
        .en,
        test_tool_registry,
        "/tmp/workspace",
        inspect_call,
        cold_snapshot.rows,
        max_run_command_activity_bytes,
    ) orelse return error.TestExpectedEqual;
    cold_snapshot.deinit();
    defer alloc.free(current_target);
    try std.testing.expectEqualStrings("session terminal-cold-session", current_target);

    try projection.observe(
        alloc,
        .{ .inspect = .{ .session_id = session_id } },
        .{ .success = .{ .inspect = .{
            .session = facts,
            .shell = "/bin/zsh",
            .cwd = "/tmp/workspace",
            .command = "npm run dev",
        } } },
    );
    try std.testing.expectEqualStrings("session terminal-cold-session", current_target);

    var learned_snapshot = try projection.snapshot(alloc);
    defer learned_snapshot.deinit();
    const next_target = try resolveTerminalDisplayTargetFromRows(
        alloc,
        .en,
        test_tool_registry,
        "/tmp/workspace",
        .{
            .id = "interact-next",
            .name = "shell",
            .arguments_json = "{\"action\":\"interact\",\"session_id\":\"terminal-cold-session\"}",
        },
        learned_snapshot.rows,
        max_run_command_activity_bytes,
    ) orelse return error.TestExpectedEqual;
    defer alloc.free(next_target);
    try std.testing.expectEqualStrings("npm run dev", next_target);
}
