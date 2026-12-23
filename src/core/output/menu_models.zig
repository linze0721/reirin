const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const credentials = @import("../auth/credentials.zig");
const model_catalog = @import("../providers/model_catalog.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const list_window = @import("../shared/list_window.zig");
const text_utils = @import("../shared/text_utils.zig");
const i18n = @import("../i18n/i18n.zig");

const Allocator = std.mem.Allocator;

pub const ModelMenuLoadState = enum {
    loading,
    ready,
    failed,
};

pub const ModelMenuCatalogState = struct {
    access_level: ?model_catalog.AccessLevel = null,
    source: ?credentials.Source = null,
    public_only_reason: ?credentials.CatalogPublicOnlyReason = null,
    private_models_hidden: bool = false,
    failure: ?Failure = null,

    pub const Failure = struct {
        category: model_catalog.FailureCategory,
        retryable: bool,
    };
};

/// One configured provider in the model menu. `label` borrows the provider id
/// from the configured registry, which outlives the menu.
pub const ProviderTab = struct {
    label: []const u8,
    state: State = .ready,

    pub const State = enum {
        ready,
        loading,
        /// No credential resolved; only `model_metadata` ids are listed.
        no_key,
    };
};

pub const ModelMenuItem = struct {
    id: []u8,
    /// Configured provider id (borrowed, see ProviderTab), or a vendor prefix
    /// for hosts without configured providers.
    provider: []const u8,
    /// Whether the row belongs to the active provider; other rows switch
    /// provider when chosen.
    active: bool = true,
    capabilities: model_capabilities.Capabilities,

    pub fn deinit(self: ModelMenuItem, alloc: Allocator) void {
        mem_utils.free(alloc, self.id);
    }
};

pub const DefaultModelSetting = enum {
    review_model,
    code_llm_model,
};

/// Leading model picker choice that clears the saved override.
pub fn defaultRowLabel(locale: i18n.Locale) []const u8 {
    return i18n.output.text(locale, .activity_model_default);
}

pub fn defaultRowDescription(locale: i18n.Locale, setting: DefaultModelSetting) []const u8 {
    return switch (setting) {
        .review_model => i18n.output.text(locale, .activity_model_default_description),
        .code_llm_model => i18n.config.text(locale, .code_llm_model_default_description),
    };
}

pub const ModelMenu = struct {
    locale: i18n.Locale = .en,
    active: bool = false,
    load_state: ModelMenuLoadState = .loading,
    /// True while background active or peer catalog loads are still in flight.
    loading: bool = false,
    catalog_state: ModelMenuCatalogState = .{},
    items: std.ArrayList(ModelMenuItem) = .empty,
    /// Configured providers in menu order. Tabs show only with two or more.
    tabs: std.ArrayList(ProviderTab) = .empty,
    /// 0 is "All"; N selects `tabs[N - 1]`.
    provider_index: usize = 0,
    selected_index: usize = 0,
    window_start: usize = 0,
    /// Optional model setting with a leading Default row and provider-qualified
    /// selections. Null selects the conversation model. Reset on close.
    default_row: ?DefaultModelSetting = null,
    query_buf: [256]u8 = undefined,
    query_len: usize = 0,

    pub fn deinit(self: *ModelMenu, alloc: Allocator) void {
        self.clearSnapshot(alloc);
        self.* = .{};
    }

    pub fn query(self: *const ModelMenu) []const u8 {
        return self.query_buf[0..self.query_len];
    }

    pub fn setQuery(self: *ModelMenu, query_text: []const u8) void {
        const len = @min(query_text.len, self.query_buf.len);
        if (len > 0) std.mem.copyForwards(u8, self.query_buf[0..len], query_text[0..len]);
        self.query_len = len;
        self.selected_index = 0;
        self.window_start = 0;
    }

    /// Provider id of the selected tab, or null for "All".
    pub fn providerFilter(self: *const ModelMenu) ?[]const u8 {
        return tabFilter(self.tabs.items, self.provider_index);
    }

    pub fn filteredItemCount(self: *const ModelMenu) usize {
        return @intFromBool(self.defaultRowVisible()) +
            modelMenuFilteredItemCount(self.items.items, self.providerFilter(), self.query());
    }

    pub fn defaultRowVisible(self: *const ModelMenu) bool {
        return defaultRowMatches(self.default_row, self.providerFilter(), self.query(), self.locale);
    }

    /// Catalog row at `display_index`; null for the Default row.
    pub fn itemAt(self: *const ModelMenu, display_index: usize) ?*const ModelMenuItem {
        const default_visible = self.defaultRowVisible();
        if (default_visible and display_index == 0) return null;
        return modelMenuItemAt(self.items.items, self.providerFilter(), self.query(), display_index - @intFromBool(default_visible));
    }

    pub fn moveVisibleItems(self: *ModelMenu, delta: i32, visible_items: u16) bool {
        const item_count = self.filteredItemCount();
        if (!self.active or self.load_state != .ready or item_count == 0) return false;

        const current: i32 = @intCast(self.selected_index % item_count);
        var next = current + delta;
        if (next < 0) next = @as(i32, @intCast(item_count)) - 1;
        if (next >= @as(i32, @intCast(item_count))) next = 0;
        self.selected_index = @intCast(next);
        self.window_start = list_window.updateEdgeStart(
            self.window_start,
            item_count,
            self.selected_index,
            @max(visible_items, 1),
        );
        return true;
    }

    pub fn moveProvider(self: *ModelMenu, delta: i32) bool {
        if (!self.active or self.load_state != .ready or delta == 0) return false;
        if (!tabsVisible(self.tabs.items)) return false;
        const count: i32 = @intCast(self.tabs.items.len + 1);
        const current: i32 = @intCast(@min(self.provider_index, self.tabs.items.len));
        const next = @mod(current + @as(i32, if (delta < 0) -1 else 1), count);
        self.provider_index = @intCast(next);
        self.selected_index = 0;
        self.window_start = 0;
        return true;
    }

    /// The selected row, or null when nothing is selectable or the Default
    /// row is selected.
    pub fn selectedItem(self: *const ModelMenu) ?*const ModelMenuItem {
        if (!self.active or self.load_state != .ready) return null;
        return self.itemAt(self.selected_index);
    }

    /// Default stays selectable while the catalog loads or fails, so a saved
    /// override can always be cleared.
    pub fn defaultRowSelected(self: *const ModelMenu) bool {
        if (!self.active or !self.defaultRowVisible()) return false;
        return self.load_state != .ready or self.selected_index == 0;
    }

    /// Caller owns the result: the bare model id for the active provider, or
    /// `provider/model` for another configured provider's row.
    pub fn selectedModelAlloc(self: *const ModelMenu, alloc: Allocator) !?[]u8 {
        const item = self.selectedItem() orelse return null;
        if (item.active) return try mem_utils.dupe(alloc, item.id);
        return try std.fmt.allocPrint(alloc, "{s}/{s}", .{ item.provider, item.id });
    }

    /// Caller owns the result: `provider/model` for every row, naming
    /// `active_provider` for the active provider's rows. A bare id remains
    /// only when no active provider is configured.
    pub fn selectedRouteAlloc(self: *const ModelMenu, alloc: Allocator, active_provider: []const u8) !?[]u8 {
        const item = self.selectedItem() orelse return null;
        const provider = if (item.active) active_provider else item.provider;
        if (provider.len == 0) return try mem_utils.dupe(alloc, item.id);
        return try std.fmt.allocPrint(alloc, "{s}/{s}", .{ provider, item.id });
    }

    pub fn clearSnapshot(self: *ModelMenu, alloc: Allocator) void {
        for (self.items.items) |item| item.deinit(alloc);
        self.items.deinit(alloc);
        self.items = .empty;
        self.tabs.deinit(alloc);
        self.tabs = .empty;
        self.provider_index = 0;
        self.selected_index = 0;
        self.window_start = 0;
    }
};

/// Tabs appear only when the menu spans more than one provider.
pub fn tabsVisible(tabs: []const ProviderTab) bool {
    return tabs.len > 1;
}

pub fn tabFilter(tabs: []const ProviderTab, provider_index: usize) ?[]const u8 {
    if (!tabsVisible(tabs) or provider_index == 0 or provider_index > tabs.len) return null;
    return tabs[provider_index - 1].label;
}

/// The Default row shows only on the All tab and while the query matches it.
pub fn defaultRowMatches(default_row: ?DefaultModelSetting, provider_filter: ?[]const u8, query: []const u8, locale: i18n.Locale) bool {
    if (default_row == null or provider_filter != null) return false;
    const query_text = std.mem.trim(u8, query, " \t\r\n");
    return query_text.len == 0 or text_utils.containsIgnoreCase(defaultRowLabel(locale), query_text);
}

pub fn modelMenuFilteredItemCount(
    items: []const ModelMenuItem,
    provider_filter: ?[]const u8,
    query: []const u8,
) usize {
    var count: usize = 0;
    for (items) |item| {
        if (modelMenuItemMatches(item, provider_filter, query)) count += 1;
    }
    return count;
}

pub fn modelMenuItemAt(
    items: []const ModelMenuItem,
    provider_filter: ?[]const u8,
    query: []const u8,
    display_index: usize,
) ?*const ModelMenuItem {
    var current: usize = 0;
    for (items) |*item| {
        if (!modelMenuItemMatches(item.*, provider_filter, query)) continue;
        if (current == display_index) return item;
        current += 1;
    }
    return null;
}

pub fn modelMenuItemMatches(
    item: ModelMenuItem,
    provider_filter: ?[]const u8,
    query: []const u8,
) bool {
    if (provider_filter) |provider| if (!std.mem.eql(u8, item.provider, provider)) return false;
    const query_text = std.mem.trim(u8, query, " \t\r\n");
    return query_text.len == 0 or
        text_utils.containsIgnoreCase(item.id, query_text) or
        text_utils.containsIgnoreCase(item.provider, query_text);
}

pub const MenuArgumentField = struct {
    name: []u8,
    required: bool,
    value: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *MenuArgumentField, alloc: Allocator) void {
        mem_utils.free(alloc, self.name);
        self.value.deinit(alloc);
        self.* = undefined;
    }
};
