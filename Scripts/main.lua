local MOD_NAME = "TheIsleSkinCommand"
local config = require("config")

local palette_name_cache = nil
local registered_hook = nil
local registered_chat_hooks = {}
local chat_hook_callback_cache = {}
local ready_logged = false
local hook_attempt = 0
local client_restart_pre_id = nil
local client_restart_post_id = nil
local support_hooks_active = false
local try_register_hooks = nil
local on_server_say = nil
local get_authority_game_mode = nil
local runtime_hook_candidates = {}
local waiting_for_runtime_discovery = false
local registered_support_hook_paths = {}
local registered_support_callbacks = {}
local inspected_runtime_structs = {}
local traced_function_names = {}
local runtime_poll_attempt = 0
local runtime_poll_scheduled = false
local retained_delayed_callbacks = {}
local runtime_controller_retry_scheduled = false
local inspect_runtime_controller = nil

local function log(message)
    print(string.format("[%s] %s", MOD_NAME, message))
end

local function debug_log(message)
    if config.log_debug then
        log(message)
    end
end

local function trim(value)
    return (value:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function normalize_hook_path(hook_path)
    if type(hook_path) ~= "string" then
        return nil
    end

    local normalized = trim(hook_path)
    normalized = normalized:gsub("^Function%s+", "")
    return normalized
end

local function has_registered_chat_hooks()
    return next(registered_chat_hooks) ~= nil
end

local function log_ready_once()
    if ready_logged or not has_registered_chat_hooks() then
        return
    end

    ready_logged = true
    log("Ready. Chat command: " .. config.command)
end

local function to_plain_string(value)
    if value == nil then
        return nil
    end

    if type(value) == "string" then
        return value
    end

    if type(value) == "number" or type(value) == "boolean" then
        return tostring(value)
    end

    local ok, string_value = pcall(function()
        if value.ToString ~= nil then
            return value:ToString()
        end
        return tostring(value)
    end)

    if ok then
        return string_value
    end

    return nil
end

local function unwrap(param)
    if param == nil then
        return nil
    end

    local current = param

    for _ = 1, 8 do
        local ok, value = pcall(function()
            if current.get ~= nil then
                return current:get()
            end
            return current
        end)

        if not ok then
            return current
        end

        if value == nil then
            return nil
        end

        if value == current then
            return value
        end

        current = value
    end

    return current
end

local function get_full_name(obj)
    if obj == nil then
        return nil
    end

    local ok, value = pcall(function()
        if obj.GetFullName ~= nil then
            return obj:GetFullName()
        end
        return tostring(obj)
    end)

    if ok then
        return value
    end

    return nil
end

local function describe_object(obj)
    if obj == nil then
        return "nil"
    end

    local full_name = get_full_name(obj)
    if full_name ~= nil then
        return tostring(full_name)
    end

    return tostring(obj)
end

local function has_member(obj, member_name)
    if obj == nil then
        return false
    end

    local ok, value = pcall(function()
        return obj[member_name]
    end)

    return ok and value ~= nil
end

local function get_property(obj, property_name)
    if obj == nil then
        return nil
    end

    local ok, value = pcall(function()
        if obj.GetPropertyValue ~= nil then
            return obj:GetPropertyValue(property_name)
        end
        return obj[property_name]
    end)

    if ok then
        return value
    end

    return nil
end

local function set_property(obj, property_name, value)
    if obj == nil then
        return false
    end

    local ok = pcall(function()
        if obj.SetPropertyValue ~= nil then
            obj:SetPropertyValue(property_name, value)
            return
        end
        obj[property_name] = value
    end)

    return ok
end

local function values_match(actual, expected)
    if actual == expected then
        return true
    end

    if type(actual) == "number" and type(expected) == "number" then
        return actual == expected
    end

    if type(actual) == "string" and type(expected) == "string" then
        return actual == expected
    end

    if type(actual) == "boolean" and type(expected) == "boolean" then
        return actual == expected
    end

    return false
end

local function set_property_verified(obj, property_name, value)
    if not set_property(obj, property_name, value) then
        return false, nil
    end

    local confirmed = unwrap(get_property(obj, property_name))
    if values_match(confirmed, value) then
        return true, confirmed
    end

    debug_log(string.format(
        "Property verification failed for %s on %s. expected=%s actual=%s",
        tostring(property_name),
        tostring(describe_object(obj)),
        tostring(value),
        tostring(confirmed)
    ))

    return false, confirmed
end

local function set_palette_field(dinosaur, palette_struct, field_name, value)
    local nested_property_name = "SkinPaletteData." .. tostring(field_name)
    local ok, confirmed = set_property_verified(dinosaur, nested_property_name, value)
    if ok then
        debug_log(string.format(
            "Updated %s directly on the dinosaur property path. confirmed=%s",
            tostring(nested_property_name),
            tostring(confirmed)
        ))
        return true
    end

    debug_log(string.format(
        "Nested property path write failed for %s. Falling back to struct proxy.",
        tostring(nested_property_name)
    ))

    ok, confirmed = set_property_verified(palette_struct, field_name, value)
    if ok then
        debug_log(string.format(
            "Updated %s on the palette struct proxy. confirmed=%s",
            tostring(field_name),
            tostring(confirmed)
        ))
        return true
    end

    return false
end

local function read_scalar_property(obj, property_name)
    local value = unwrap(get_property(obj, property_name))
    if type(value) == "number" or type(value) == "boolean" or type(value) == "string" then
        return value
    end
    return nil
end

local function build_skin_palette_payload(current_palette, palette_index)
    local payload = {}

    for section_index = 1, 6 do
        local field_name = "Section" .. tostring(section_index)
        if config.set_all_sections or section_index == 1 then
            payload[field_name] = palette_index
        else
            local existing_value = read_scalar_property(current_palette, field_name)
            payload[field_name] = existing_value ~= nil and existing_value or 0
        end
    end

    local variation = 0.0
    if config.preserve_variation then
        local current_variation = read_scalar_property(current_palette, "Variation")
        if type(current_variation) == "number" then
            variation = current_variation
        end
    end

    payload.Variation = variation
    return payload
end

local function build_linear_color(r, g, b, a)
    return {
        R = r,
        G = g,
        B = b,
        A = a or 1.0,
    }
end

local function clone_linear_color(color)
    return build_linear_color(
        tonumber(color.R) or 0.0,
        tonumber(color.G) or 0.0,
        tonumber(color.B) or 0.0,
        tonumber(color.A) or 1.0
    )
end

local function scale_linear_color(color, factor, offset)
    local adjusted = clone_linear_color(color)
    adjusted.R = math.max(0.0, math.min(1.0, adjusted.R * factor + (offset or 0.0)))
    adjusted.G = math.max(0.0, math.min(1.0, adjusted.G * factor + (offset or 0.0)))
    adjusted.B = math.max(0.0, math.min(1.0, adjusted.B * factor + (offset or 0.0)))
    return adjusted
end

local function tint_linear_color(color, factor)
    local adjusted = clone_linear_color(color)
    adjusted.R = math.max(0.0, math.min(1.0, adjusted.R * factor))
    adjusted.G = math.max(0.0, math.min(1.0, adjusted.G * factor))
    adjusted.B = math.max(0.0, math.min(1.0, adjusted.B * factor))
    return adjusted
end

local function neonize_linear_color(color)
    local adjusted = clone_linear_color(color)
    local max_channel = math.max(adjusted.R, adjusted.G, adjusted.B)
    local min_channel = math.min(adjusted.R, adjusted.G, adjusted.B)
    if max_channel <= 0.0 then
        return adjusted
    end

    local spread = max_channel - min_channel

    -- Near-neutral dark colors like black should stay dark instead of being
    -- normalized into white.
    if max_channel <= 0.16 and spread <= 0.04 then
        return build_linear_color(0.02, 0.02, 0.02, adjusted.A or 1.0)
    end

    adjusted.R = math.max(0.0, math.min(1.0, (adjusted.R / max_channel) ^ 1.10))
    adjusted.G = math.max(0.0, math.min(1.0, (adjusted.G / max_channel) ^ 1.10))
    adjusted.B = math.max(0.0, math.min(1.0, (adjusted.B / max_channel) ^ 1.10))
    return adjusted
end

local function clamp_number(value, min_value, max_value, fallback)
    local numeric = tonumber(value)
    if numeric == nil then
        return fallback
    end

    if numeric < min_value then
        return min_value
    end

    if numeric > max_value then
        return max_value
    end

    return numeric
end

local customizer_presets = {
    blue = {
        skin_code = "blue",
        skin_variation = 0.42,
        male_display = build_linear_color(0.18, 0.34, 0.86, 1.0),
        markings = build_linear_color(0.42, 0.71, 0.98, 1.0),
        body = build_linear_color(0.16, 0.30, 0.82, 1.0),
        flank = build_linear_color(0.09, 0.20, 0.55, 1.0),
        underbelly = build_linear_color(0.56, 0.72, 0.88, 1.0),
        detail1 = build_linear_color(0.72, 0.88, 1.0, 1.0),
        eyes = build_linear_color(0.95, 0.92, 0.55, 1.0),
    },
    red = {
        skin_code = "red",
        skin_variation = 0.38,
        male_display = build_linear_color(0.78, 0.16, 0.12, 1.0),
        markings = build_linear_color(0.96, 0.40, 0.28, 1.0),
        body = build_linear_color(0.72, 0.12, 0.10, 1.0),
        flank = build_linear_color(0.38, 0.06, 0.06, 1.0),
        underbelly = build_linear_color(0.86, 0.58, 0.48, 1.0),
        detail1 = build_linear_color(0.98, 0.72, 0.58, 1.0),
        eyes = build_linear_color(0.96, 0.84, 0.30, 1.0),
    },
    purple = {
        skin_code = "purple",
        skin_variation = 0.44,
        male_display = build_linear_color(0.45, 0.20, 0.78, 1.0),
        markings = build_linear_color(0.74, 0.54, 0.96, 1.0),
        body = build_linear_color(0.38, 0.16, 0.68, 1.0),
        flank = build_linear_color(0.20, 0.08, 0.36, 1.0),
        underbelly = build_linear_color(0.76, 0.66, 0.88, 1.0),
        detail1 = build_linear_color(0.88, 0.82, 1.0, 1.0),
        eyes = build_linear_color(0.98, 0.88, 0.52, 1.0),
    },
    pink = {
        skin_code = "pink",
        skin_variation = 0.33,
        male_display = build_linear_color(0.86, 0.34, 0.56, 1.0),
        markings = build_linear_color(0.98, 0.72, 0.82, 1.0),
        body = build_linear_color(0.82, 0.30, 0.50, 1.0),
        flank = build_linear_color(0.48, 0.16, 0.28, 1.0),
        underbelly = build_linear_color(0.98, 0.82, 0.86, 1.0),
        detail1 = build_linear_color(1.0, 0.92, 0.95, 1.0),
        eyes = build_linear_color(0.66, 0.24, 0.38, 1.0),
    },
    green = {
        skin_code = "green",
        skin_variation = 0.47,
        male_display = build_linear_color(0.18, 0.54, 0.24, 1.0),
        markings = build_linear_color(0.56, 0.82, 0.34, 1.0),
        body = build_linear_color(0.16, 0.48, 0.22, 1.0),
        flank = build_linear_color(0.10, 0.28, 0.12, 1.0),
        underbelly = build_linear_color(0.70, 0.84, 0.56, 1.0),
        detail1 = build_linear_color(0.88, 0.94, 0.52, 1.0),
        eyes = build_linear_color(0.98, 0.72, 0.18, 1.0),
    },
    black = {
        skin_code = "black",
        skin_variation = 0.58,
        male_display = build_linear_color(0.14, 0.14, 0.16, 1.0),
        markings = build_linear_color(0.34, 0.34, 0.38, 1.0),
        body = build_linear_color(0.10, 0.10, 0.12, 1.0),
        flank = build_linear_color(0.05, 0.05, 0.06, 1.0),
        underbelly = build_linear_color(0.26, 0.26, 0.28, 1.0),
        detail1 = build_linear_color(0.52, 0.52, 0.56, 1.0),
        eyes = build_linear_color(0.92, 0.70, 0.22, 1.0),
    },
    white = {
        skin_code = "white",
        skin_variation = 0.24,
        male_display = build_linear_color(0.86, 0.86, 0.84, 1.0),
        markings = build_linear_color(0.96, 0.96, 0.94, 1.0),
        body = build_linear_color(0.82, 0.82, 0.80, 1.0),
        flank = build_linear_color(0.64, 0.64, 0.62, 1.0),
        underbelly = build_linear_color(0.98, 0.98, 0.96, 1.0),
        detail1 = build_linear_color(0.76, 0.84, 0.90, 1.0),
        eyes = build_linear_color(0.62, 0.74, 0.90, 1.0),
    },
    orange = {
        skin_code = "orange",
        skin_variation = 0.36,
        male_display = build_linear_color(0.84, 0.42, 0.10, 1.0),
        markings = build_linear_color(0.98, 0.70, 0.24, 1.0),
        body = build_linear_color(0.78, 0.36, 0.08, 1.0),
        flank = build_linear_color(0.40, 0.18, 0.04, 1.0),
        underbelly = build_linear_color(0.96, 0.82, 0.56, 1.0),
        detail1 = build_linear_color(0.98, 0.90, 0.54, 1.0),
        eyes = build_linear_color(0.38, 0.22, 0.08, 1.0),
    },
    yellow = {
        skin_code = "yellow",
        skin_variation = 0.31,
        male_display = build_linear_color(0.82, 0.72, 0.18, 1.0),
        markings = build_linear_color(0.98, 0.90, 0.46, 1.0),
        body = build_linear_color(0.74, 0.66, 0.14, 1.0),
        flank = build_linear_color(0.40, 0.34, 0.08, 1.0),
        underbelly = build_linear_color(0.96, 0.92, 0.70, 1.0),
        detail1 = build_linear_color(0.62, 0.48, 0.10, 1.0),
        eyes = build_linear_color(0.92, 0.46, 0.12, 1.0),
    },
    brown = {
        skin_code = "brown",
        skin_variation = 0.50,
        male_display = build_linear_color(0.42, 0.24, 0.12, 1.0),
        markings = build_linear_color(0.68, 0.50, 0.30, 1.0),
        body = build_linear_color(0.36, 0.20, 0.10, 1.0),
        flank = build_linear_color(0.18, 0.10, 0.05, 1.0),
        underbelly = build_linear_color(0.70, 0.60, 0.44, 1.0),
        detail1 = build_linear_color(0.90, 0.82, 0.66, 1.0),
        eyes = build_linear_color(0.96, 0.70, 0.24, 1.0),
    },
    grey = {
        skin_code = "grey",
        skin_variation = 0.46,
        male_display = build_linear_color(0.44, 0.46, 0.48, 1.0),
        markings = build_linear_color(0.72, 0.74, 0.76, 1.0),
        body = build_linear_color(0.38, 0.40, 0.42, 1.0),
        flank = build_linear_color(0.20, 0.22, 0.24, 1.0),
        underbelly = build_linear_color(0.78, 0.80, 0.82, 1.0),
        detail1 = build_linear_color(0.92, 0.94, 0.96, 1.0),
        eyes = build_linear_color(0.70, 0.82, 0.94, 1.0),
    },
}

local function read_linear_color_property(obj, property_name, fallback_color)
    local default_color = clone_linear_color(fallback_color or build_linear_color(0.5, 0.5, 0.5, 1.0))
    if obj == nil then
        return default_color
    end

    local value = unwrap(get_property(obj, property_name))
    if value == nil then
        return default_color
    end

    return build_linear_color(
        tonumber(read_scalar_property(value, "R")) or default_color.R,
        tonumber(read_scalar_property(value, "G")) or default_color.G,
        tonumber(read_scalar_property(value, "B")) or default_color.B,
        tonumber(read_scalar_property(value, "A")) or default_color.A
    )
end

local function apply_color_modifier(payload, modifier_name)
    if modifier_name ~= "neon" then
        return payload
    end

    -- Flatten pattern-driven contrast so neon reads as one continuous color.
    payload.PatternIndex = 0
    payload.SkinVariation = 0.0

    local solid_neon = neonize_linear_color(payload.BodyColor)
    payload.MaleDisplayColor = clone_linear_color(solid_neon)
    payload.MarkingsColor = clone_linear_color(solid_neon)
    payload.BodyColor = clone_linear_color(solid_neon)
    payload.FlankColor = clone_linear_color(solid_neon)
    payload.UnderbellyColor = clone_linear_color(solid_neon)
    payload.Detail1Color = clone_linear_color(solid_neon)
    payload.EyesColor = clone_linear_color(solid_neon)
    return payload
end

local function build_customizer_payload(current_customizer, color_name, modifier_name)
    if current_customizer == nil and color_name == nil then
        return nil
    end

    local payload = {}
    local preset = customizer_presets[color_name]

    payload.bIsFemale = read_scalar_property(current_customizer, "bIsFemale") == true

    local variation = clamp_number(read_scalar_property(current_customizer, "SkinVariation"), 0.0, 1.0, 0.5)
    if preset ~= nil and type(preset.skin_variation) == "number" then
        variation = clamp_number(preset.skin_variation, 0.0, 1.0, variation)
    end
    payload.SkinVariation = variation

    local pattern_index = read_scalar_property(current_customizer, "PatternIndex")
    if type(pattern_index) ~= "number" or pattern_index < 0 or pattern_index > 255 then
        pattern_index = 0
    end
    payload.PatternIndex = math.floor(pattern_index)

    local existing_skin_code = read_scalar_property(current_customizer, "SkinCode")
    if type(existing_skin_code) ~= "string" then
        existing_skin_code = ""
    end
    payload.SkinCode = preset ~= nil and tostring(preset.skin_code or color_name) or existing_skin_code

    payload.MaleDisplayColor = read_linear_color_property(current_customizer, "MaleDisplayColor", build_linear_color(0.5, 0.5, 0.5, 1.0))
    payload.MarkingsColor = read_linear_color_property(current_customizer, "MarkingsColor", payload.MaleDisplayColor)
    payload.BodyColor = read_linear_color_property(current_customizer, "BodyColor", payload.MaleDisplayColor)
    payload.FlankColor = read_linear_color_property(current_customizer, "FlankColor", payload.BodyColor)
    payload.UnderbellyColor = read_linear_color_property(current_customizer, "UnderbellyColor", payload.BodyColor)
    payload.Detail1Color = read_linear_color_property(current_customizer, "Detail1Color", payload.MarkingsColor)
    payload.EyesColor = read_linear_color_property(current_customizer, "EyesColor", payload.MarkingsColor)

    if preset ~= nil then
        payload.MaleDisplayColor = clone_linear_color(preset.male_display or payload.MaleDisplayColor)
        payload.MarkingsColor = clone_linear_color(preset.markings or payload.MarkingsColor)
        payload.BodyColor = clone_linear_color(preset.body or payload.BodyColor)
        payload.FlankColor = clone_linear_color(preset.flank or payload.FlankColor)
        payload.UnderbellyColor = clone_linear_color(preset.underbelly or payload.UnderbellyColor)
        payload.Detail1Color = clone_linear_color(preset.detail1 or payload.Detail1Color)
        payload.EyesColor = clone_linear_color(preset.eyes or payload.EyesColor)
    end

    return apply_color_modifier(payload, modifier_name)
end

local function call_method_ex(obj, method_name, ...)
    if obj == nil then
        return false, nil
    end

    local args = table.pack(...)
    local method = nil

    local ok, result = pcall(function()
        method = obj[method_name]
        if method == nil then
            error("missing method: " .. tostring(method_name))
        end

        return method(obj, table.unpack(args, 1, args.n))
    end)

    if ok then
        return true, result
    end

    local first_error = result

    ok, result = pcall(function()
        if method == nil then
            method = obj[method_name]
        end
        if method == nil then
            error("missing method: " .. tostring(method_name))
        end

        return method(table.unpack(args, 1, args.n))
    end)

    if ok then
        debug_log(string.format(
            "call_method recovered for %s after retrying without explicit UObject context.",
            tostring(method_name)
        ))
        return true, result
    end

    debug_log(string.format(
        "call_method failed for %s: first=%s second=%s",
        tostring(method_name),
        tostring(first_error),
        tostring(result)
    ))
    return false, nil
end

local function call_method(obj, method_name, ...)
    local ok, result = call_method_ex(obj, method_name, ...)
    if not ok then
        return nil
    end
    return result
end

local function try_call_method(obj, method_name, success_message, failure_message)
    local ok, result = call_method_ex(obj, method_name)
    if ok then
        if success_message ~= nil then
            if string.find(success_message, "%s", 1, true) ~= nil then
                debug_log(string.format(success_message, tostring(result)))
            else
                debug_log(success_message)
            end
        end
        return true, result
    end

    if failure_message ~= nil then
        debug_log(failure_message)
    end

    return false, nil
end

local function find_object(candidates)
    for _, candidate in ipairs(candidates) do
        local found = nil

        local ok = pcall(function()
            if StaticFindObject ~= nil then
                found = StaticFindObject(candidate)
            end
        end)

        if ok and found ~= nil then
            return found
        end

        ok = pcall(function()
            if FindFirstOf ~= nil then
                found = FindFirstOf(candidate)
            end
        end)

        if ok and found ~= nil then
            return found
        end
    end

    return nil
end

local function schedule_with_delay(delay_ms, callback)
    if ExecuteWithDelay ~= nil then
        ExecuteWithDelay(delay_ms, callback)
        return true
    end

    if ExecuteInGameThreadWithDelay ~= nil then
        ExecuteInGameThreadWithDelay(delay_ms, callback)
        return true
    end

    return false
end

local function schedule_retained_callback(key, delay_ms, callback)
    local wrapped_callback = function()
        retained_delayed_callbacks[key] = nil
        callback()
    end

    retained_delayed_callbacks[key] = wrapped_callback
    local ok = schedule_with_delay(delay_ms, wrapped_callback)
    if not ok then
        retained_delayed_callbacks[key] = nil
    end

    return ok
end

local function schedule_runtime_controller_retry(player_controller, reason, extra_obj)
    if runtime_controller_retry_scheduled then
        return
    end

    local delay_ms = math.max(math.floor((config.hook_retry_delay_ms or 1000) / 2), 250)
    runtime_controller_retry_scheduled = schedule_retained_callback("runtime_controller_retry", delay_ms, function()
        runtime_controller_retry_scheduled = false
        inspect_runtime_controller(player_controller, tostring(reason) .. "Retry", extra_obj)
    end)

    if runtime_controller_retry_scheduled then
        debug_log(string.format(
            "Scheduled runtime controller retry in %dms for %s.",
            delay_ms,
            tostring(get_full_name(player_controller))
        ))
    else
        debug_log("Failed to schedule runtime controller retry.")
    end
end

local function is_class_like_full_name(full_name)
    if type(full_name) ~= "string" then
        return false
    end

    return string.find(full_name, "Class ", 1, true) == 1
        or string.find(full_name, "BlueprintGeneratedClass ", 1, true) == 1
end

local function get_valid_class_like_object(obj)
    if obj == nil then
        return nil
    end

    if is_class_like_full_name(get_full_name(obj)) then
        return obj
    end

    return nil
end

local function get_struct_for_function_scan(obj)
    if obj == nil then
        return nil
    end

    local full_name = get_full_name(obj)
    if is_class_like_full_name(full_name) then
        return obj
    end

    local class_from_method = get_valid_class_like_object(unwrap(call_method(obj, "GetClass")))
    if class_from_method ~= nil then
        return class_from_method
    end

    local class_property = unwrap(get_property(obj, "Class"))
    local class_from_property = get_valid_class_like_object(class_property)
    if class_from_property ~= nil then
        return class_from_property
    end

    if type(full_name) == "string" then
        if string.find(full_name, "PersistentLevel.", 1, true) ~= nil then
            return class_from_method or class_from_property
        end

        if string.find(full_name, "Default__", 1, true) ~= nil then
            return class_from_method or class_from_property
        end
    end

    return nil
end

local function get_next_super_struct(struct_obj)
    if struct_obj == nil then
        return nil
    end

    local super_from_method = get_valid_class_like_object(unwrap(call_method(struct_obj, "GetSuperStruct")))
    if super_from_method ~= nil then
        return super_from_method
    end

    return get_valid_class_like_object(unwrap(get_property(struct_obj, "SuperStruct")))
end

local dumped_class_labels = {}

local function matches_any_pattern(name, patterns)
    if type(name) ~= "string" then
        return false
    end
    for _, pattern in ipairs(patterns) do
        if string.find(name, pattern) ~= nil then
            return true
        end
    end
    return false
end

-- One-shot reflection dump for a UObject's class hierarchy. Logs every
-- function and property whose full name matches one of `keyword_patterns`.
-- Deduped per label+class so repeated scans don't spam the log.
local function dump_class_members(obj, label, keyword_patterns)
    if obj == nil then
        log(string.format("dump[%s]: object is nil.", tostring(label)))
        return
    end

    local class_obj = get_struct_for_function_scan(obj)
    if class_obj == nil then
        log(string.format("dump[%s]: unresolved class for %s.", tostring(label), describe_object(obj)))
        return
    end

    local class_name = get_full_name(class_obj) or tostring(class_obj)
    local dedup_key = tostring(label) .. "|" .. class_name
    if dumped_class_labels[dedup_key] then
        return
    end
    dumped_class_labels[dedup_key] = true

    log(string.format("dump[%s]: class=%s source=%s", tostring(label), class_name, describe_object(obj)))

    local current_struct = class_obj
    while current_struct ~= nil do
        local struct_name = get_full_name(current_struct) or tostring(current_struct)

        local fn_ok, fn_err = pcall(function()
            if current_struct.ForEachFunction == nil then
                return
            end

            current_struct:ForEachFunction(function(func)
                local full_name = get_full_name(func)
                if matches_any_pattern(full_name, keyword_patterns) then
                    log(string.format("dump[%s] fn %s :: %s", tostring(label), struct_name, tostring(full_name)))
                end
            end)
        end)
        if not fn_ok then
            debug_log(string.format("dump[%s] fn enumeration failed on %s: %s", tostring(label), struct_name, tostring(fn_err)))
        end

        local prop_ok, prop_err = pcall(function()
            if current_struct.ForEachProperty == nil then
                return
            end

            current_struct:ForEachProperty(function(prop)
                local full_name = get_full_name(prop)
                if matches_any_pattern(full_name, keyword_patterns) then
                    log(string.format("dump[%s] prop %s :: %s", tostring(label), struct_name, tostring(full_name)))
                end
            end)
        end)
        if not prop_ok then
            debug_log(string.format("dump[%s] prop enumeration failed on %s: %s", tostring(label), struct_name, tostring(prop_err)))
        end

        current_struct = get_next_super_struct(current_struct)
    end
end

local function probe_existence(obj, name)
    if obj == nil then
        return "_"
    end
    return has_member(obj, name) and "Y" or "."
end

-- Walks the class chain and finds the named UFunction, then enumerates its
-- parameter properties. UE4SS's UFunction __call error
-- "expected N parameters, received M" counts ALL properties (inputs, outputs,
-- refs, and return value) — this helper logs the actual list so we stop
-- guessing the UFunction signature. Enumeration happens INSIDE the
-- ForEachFunction callback so the UFunction reference stays valid.
local function inspect_function_signature(obj, func_name)
    if obj == nil then
        log(string.format("sig[%s]: object nil", tostring(func_name)))
        return
    end
    local class_obj = get_struct_for_function_scan(obj)
    if class_obj == nil then
        log(string.format("sig[%s]: no class", tostring(func_name)))
        return
    end

    local current_struct = class_obj
    while current_struct ~= nil do
        local result_logged = false
        local struct_name = get_full_name(current_struct) or tostring(current_struct)
        local outer_ok, outer_err = pcall(function()
            if current_struct.ForEachFunction == nil then
                return
            end
            current_struct:ForEachFunction(function(func)
                local full_name = get_full_name(func) or ""
                if string.find(full_name, ":" .. func_name .. "$") == nil then
                    return
                end

                local found_via = {}

                -- Path A: ForEachProperty on the UFunction (UStruct method).
                local path_a_params = {}
                if type(func.ForEachProperty) == "function" then
                    local ok_a, err_a = pcall(function()
                        func:ForEachProperty(function(prop)
                            local full = tostring(get_full_name(prop) or prop)
                            local short = full:match("([^:/.]+)$") or full
                            local kind = full:match("^(%w+Property)") or "?"
                            path_a_params[#path_a_params + 1] = string.format("%s:%s", short, kind)
                        end)
                    end)
                    if not ok_a then
                        path_a_params[#path_a_params + 1] = "[err:" .. tostring(err_a) .. "]"
                    end
                    found_via[#found_via + 1] = "ForEachProperty=[" .. table.concat(path_a_params, ",") .. "]"
                end

                -- Path B: walk the Children linked list via ChildProperties first,
                -- then fall back to Children.
                local path_b_params = {}
                local b_source = nil
                local ok_b_probe, child_head = pcall(function()
                    if func.ChildProperties ~= nil then
                        return func.ChildProperties, "ChildProperties"
                    end
                    return func.Children, "Children"
                end)
                if ok_b_probe and child_head ~= nil then
                    b_source = (func.ChildProperties ~= nil) and "ChildProperties" or "Children"
                    local ok_b, err_b = pcall(function()
                        local child = child_head
                        local guard = 0
                        while child ~= nil and guard < 48 do
                            guard = guard + 1
                            local full = tostring(get_full_name(child) or child)
                            local short = full:match("([^:/.]+)$") or full
                            local kind = full:match("^(%w+Property)") or "?"
                            path_b_params[#path_b_params + 1] = string.format("%s:%s", short, kind)
                            local next_child = nil
                            pcall(function() next_child = child.Next end)
                            if next_child == nil then
                                pcall(function() next_child = child:GetNextProperty() end)
                            end
                            if next_child == child then
                                break
                            end
                            child = next_child
                        end
                    end)
                    if not ok_b then
                        path_b_params[#path_b_params + 1] = "[err:" .. tostring(err_b) .. "]"
                    end
                    found_via[#found_via + 1] = b_source .. "=[" .. table.concat(path_b_params, ",") .. "]"
                end

                -- Path C: list available keys/methods on the UFunction wrapper so
                -- we can see what UE4SS actually exposes for introspection.
                local path_c_methods = {}
                for _, probe in ipairs({
                    "GetNumParms", "NumParms", "ParmsSize", "ReturnValueOffset",
                    "GetClass", "GetOuter", "GetSuperStruct", "GetChildren",
                    "GetFunctionFlags", "FunctionFlags", "GetPropertiesSize"
                }) do
                    local t = type(func[probe])
                    if t ~= "nil" then
                        local val_repr = t
                        if t ~= "function" then
                            local ok_read, raw = pcall(function() return func[probe] end)
                            if ok_read then val_repr = t .. "=" .. tostring(raw) end
                        else
                            local ok_call, raw = pcall(function() return func[probe](func) end)
                            if ok_call then val_repr = "fn()->" .. tostring(raw) end
                        end
                        path_c_methods[#path_c_methods + 1] = probe .. ":" .. val_repr
                    end
                end
                if #path_c_methods > 0 then
                    found_via[#found_via + 1] = "wrapper=[" .. table.concat(path_c_methods, " | ") .. "]"
                end

                log(string.format("sig[%s] on %s %s",
                    tostring(func_name), struct_name, table.concat(found_via, " ")))
                result_logged = true
            end)
        end)
        if not outer_ok then
            log(string.format("sig[%s]: outer err on %s: %s", tostring(func_name), struct_name, tostring(outer_err)))
        end

        if result_logged then
            return
        end

        current_struct = get_next_super_struct(current_struct)
    end
    log(string.format("sig[%s]: not found on class chain", tostring(func_name)))
end

-- Actually invoke each candidate and log the raw outcome. Unlike
-- probe_existence/has_member (which gives false positives on this UE4SS build
-- because obj[name] returns truthy for missing UFunctions) and unlike
-- call_method_ex (which swallows errors into debug_log), this surfaces the
-- pcall error verbatim so we can see "argument count mismatch", "invalid
-- signature", or "no such member" directly in the log. Successful calls also
-- take effect (this doubles as the refill write when the call is the right
-- shape).
local function diagnostic_call_list(obj, label, call_list)
    if obj == nil then
        log(string.format("diag[%s]: object nil, skipping.", tostring(label)))
        return
    end

    for _, entry in ipairs(call_list) do
        local method_name = entry[1]
        local args = entry[2] or {}
        local arg_descs = {}
        for _, a in ipairs(args) do
            local t = type(a)
            if t == "userdata" then
                arg_descs[#arg_descs + 1] = "<uobject>"
            elseif t == "string" then
                arg_descs[#arg_descs + 1] = string.format("%q", a)
            else
                arg_descs[#arg_descs + 1] = tostring(a)
            end
        end
        local sig = string.format("%s(%s)", method_name, table.concat(arg_descs, ","))

        local ok, result = pcall(function()
            local method = obj[method_name]
            if method == nil then
                error("no such member")
            end
            return method(obj, table.unpack(args))
        end)

        if ok then
            log(string.format("diag[%s] %s OK -> %s(%s)", tostring(label), sig, tostring(result), type(result)))
        else
            log(string.format("diag[%s] %s ERR %s", tostring(label), sig, tostring(result)))
        end
    end
end

local function log_runtime_object_details(reason, obj)
    if obj == nil then
        debug_log(string.format("%s object=nil", tostring(reason)))
        return
    end

    local details = {
        string.format("%s object=%s", tostring(reason), describe_object(obj)),
        string.format("raw=%s", tostring(obj)),
        string.format("has.GetFullName=%s", tostring(has_member(obj, "GetFullName"))),
        string.format("has.ForEachFunction=%s", tostring(has_member(obj, "ForEachFunction"))),
        string.format("has.GetClass=%s", tostring(has_member(obj, "GetClass"))),
        string.format("has.Class=%s", tostring(has_member(obj, "Class"))),
        string.format("has.GetOuter=%s", tostring(has_member(obj, "GetOuter"))),
        string.format("has.Outer=%s", tostring(has_member(obj, "Outer"))),
        string.format("has.GetSuperStruct=%s", tostring(has_member(obj, "GetSuperStruct"))),
        string.format("has.Children=%s", tostring(has_member(obj, "Children"))),
    }

    debug_log(table.concat(details, " | "))

    local class_from_property = unwrap(get_property(obj, "Class"))
    if class_from_property ~= nil then
        debug_log(string.format(
            "%s Class property -> %s",
            tostring(reason),
            describe_object(class_from_property)
        ))
    end

    local outer_from_property = unwrap(get_property(obj, "Outer"))
    if outer_from_property ~= nil then
        debug_log(string.format(
            "%s Outer property -> %s",
            tostring(reason),
            describe_object(outer_from_property)
        ))
    end
end

local function get_controlled_dinosaur(player_controller)
    local player_state = player_controller ~= nil and unwrap(get_property(player_controller, "PlayerState")) or nil
    if player_state ~= nil then
        local authority_game_mode = get_authority_game_mode(player_controller)
        if authority_game_mode ~= nil then
            local gm_character = unwrap(call_method(authority_game_mode, "GetCharacterByPlayerState", player_state))
            if gm_character ~= nil then
                debug_log(string.format(
                    "Resolved controlled dinosaur via authority game mode: %s",
                    tostring(describe_object(gm_character))
                ))
                return gm_character
            end
        end
    end

    local pawn = unwrap(get_property(player_controller, "Pawn"))
    if pawn ~= nil then
        return pawn
    end

    local acknowledged_pawn = unwrap(get_property(player_controller, "AcknowledgedPawn"))
    if acknowledged_pawn ~= nil then
        return acknowledged_pawn
    end

    local old_character = unwrap(get_property(player_controller, "OldCharacter"))
    if old_character ~= nil then
        return old_character
    end

    return nil
end

local function get_world_from_object(obj)
    if obj == nil then
        return nil
    end

    local world = unwrap(call_method(obj, "GetWorld"))
    if world ~= nil then
        return world
    end

    world = unwrap(get_property(obj, "World"))
    if world ~= nil then
        return world
    end

    local outer = unwrap(get_property(obj, "Outer"))
    if outer ~= nil and outer ~= obj then
        return get_world_from_object(outer)
    end

    return nil
end

get_authority_game_mode = function(world_context)
    local world = get_world_from_object(world_context)
    if world == nil then
        return nil
    end

    local game_mode = unwrap(get_property(world, "AuthorityGameMode"))
    if game_mode ~= nil then
        return game_mode
    end

    game_mode = unwrap(get_property(world, "GameMode"))
    if game_mode ~= nil then
        return game_mode
    end

    return nil
end

local function get_skin_palette_library()
    return find_object({
        "/Script/TheIsle.Default__ISkinPaletteFunctionLibrary",
        "/Script/TheIsle.Default__UISkinPaletteFunctionLibrary",
        "UISkinPaletteFunctionLibrary",
    })
end

local function build_palette_name_cache()
    if palette_name_cache ~= nil then
        return palette_name_cache
    end

    palette_name_cache = {}

    if config.enable_dynamic_palette_lookup == false then
        debug_log("Dynamic palette lookup is disabled in config; using explicit fallback indices only.")
        return palette_name_cache
    end

    local library = get_skin_palette_library()
    if library == nil then
        debug_log("Skin palette function library was not found; dynamic name lookup disabled.")
        return palette_name_cache
    end

    local color_count = call_method(library, "GetSkinPaletteColorCount")
    if type(color_count) ~= "number" then
        debug_log("GetSkinPaletteColorCount failed; dynamic name lookup disabled.")
        return palette_name_cache
    end

    for index = 0, color_count - 1 do
        local color_data = call_method(library, "GetSkinPaletteColorData", index)
        local name = trim((to_plain_string(get_property(color_data, "Name")) or ""):lower())
        if name ~= "" then
            palette_name_cache[name] = index
        end
    end

    debug_log(string.format("Cached %d named skin palette entries.", color_count))
    return palette_name_cache
end

local function resolve_command_color(raw_color)
    local normalized = trim(raw_color:lower())
    for canonical_name, aliases in pairs(config.color_aliases) do
        if normalized == canonical_name then
            return canonical_name
        end

        for _, alias in ipairs(aliases) do
            if normalized == alias then
                return canonical_name
            end
        end
    end

    return nil
end

local function resolve_palette_index(color_name)
    local explicit_index = config.fallback_palette_index[color_name]
    if type(explicit_index) == "number" then
        return explicit_index
    end

    local palette_cache = build_palette_name_cache()
    if palette_cache[color_name] ~= nil then
        return palette_cache[color_name]
    end

    local aliases = config.color_aliases[color_name] or {}
    for _, alias in ipairs(aliases) do
        if palette_cache[alias] ~= nil then
            return palette_cache[alias]
        end
    end

    for palette_name, index in pairs(palette_cache) do
        if string.find(palette_name, color_name, 1, true) ~= nil then
            return index
        end

        for _, alias in ipairs(aliases) do
            if string.find(palette_name, alias, 1, true) ~= nil then
                return index
            end
        end
    end

    return nil
end

local function apply_palette_index_to_dinosaur(dinosaur, palette_index, color_name, modifier_name)
    if dinosaur == nil then
        return false, "No controlled dinosaur was found."
    end

    debug_log(string.format(
        "Applying skin update to %s using palette=%s color=%s",
        tostring(describe_object(dinosaur)),
        tostring(palette_index),
        tostring(color_name)
    ))

    -- Enable skin palette mode.
    if not set_property(dinosaur, "bUseSkinPalette", true) then
        debug_log("Warning: could not set bUseSkinPalette.")
    else
        debug_log("Enabled bUseSkinPalette.")
    end

    local palette_write_ok = false
    local set_palette_ok = false
    if type(palette_index) == "number" then
        local current_palette = unwrap(get_property(dinosaur, "SkinPaletteData"))
        local palette_payload = build_skin_palette_payload(current_palette, palette_index)
        debug_log(string.format(
            "SkinPaletteData payload: Section1=%s Variation=%s",
            tostring(palette_payload.Section1),
            tostring(palette_payload.Variation)
        ))

        palette_write_ok = set_property(dinosaur, "SkinPaletteData", palette_payload)
        debug_log("SkinPaletteData write result: " .. tostring(palette_write_ok))

        if palette_write_ok then
            set_palette_ok = select(1, call_method_ex(dinosaur, "SetSkinPalette", palette_payload))
            debug_log("SetSkinPalette result: " .. tostring(set_palette_ok))
        end
    else
        debug_log("No palette index available; using CustomizerData-only path.")
    end

    local customizer_write_ok = false
    local customizer_payload = build_customizer_payload(unwrap(get_property(dinosaur, "CustomizerData")), color_name, modifier_name)
    if customizer_payload ~= nil then
        customizer_write_ok = set_property(dinosaur, "CustomizerData", customizer_payload)
        debug_log(string.format(
            "CustomizerData write result: %s PatternIndex=%s SkinCode=%s BodyColor=(%.2f, %.2f, %.2f)",
            tostring(customizer_write_ok),
            tostring(customizer_payload.PatternIndex),
            tostring(customizer_payload.SkinCode),
            tonumber(customizer_payload.BodyColor.R) or 0.0,
            tonumber(customizer_payload.BodyColor.G) or 0.0,
            tonumber(customizer_payload.BodyColor.B) or 0.0
        ))

        local temporary_skin_write_ok = set_property(dinosaur, "TemporarySkinData", customizer_payload)
        if temporary_skin_write_ok then
            debug_log("TemporarySkinData write result: true")
        end
    end

    set_property(dinosaur, "bIsZombieMode", false)

    local update_ok = select(1, call_method_ex(dinosaur, "ForceNetUpdate"))
    debug_log("ForceNetUpdate result: " .. tostring(update_ok))

    if palette_write_ok or customizer_write_ok or set_palette_ok then
        return true, nil
    end

    return false, "Neither SkinPaletteData nor CustomizerData could be updated."
end

local function handle_skin_command(player_controller, message_text)
    local escaped_command = config.command:gsub("([^%w])", "%%%1")
    local command_without_slash = trim((config.command:gsub("^/+", "")))
    local raw_color = string.match(message_text, "^" .. escaped_command .. "%s*(.*)$")
    local bang_command = "!" .. command_without_slash

    if raw_color == nil and command_without_slash ~= "" and command_without_slash ~= config.command then
        local alt_pattern = "^" .. command_without_slash:gsub("([^%w])", "%%%1") .. "%s*(.*)$"
        raw_color = string.match(message_text, alt_pattern)
    end

    if raw_color == nil and command_without_slash ~= "" then
        local bang_pattern = "^" .. bang_command:gsub("([^%w])", "%%%1") .. "%s*(.*)$"
        raw_color = string.match(message_text, bang_pattern)
    end

    if raw_color == nil then
        return false
    end

    raw_color = trim(raw_color)
    debug_log("Handling skin command payload: " .. tostring(raw_color))

    if raw_color == "" or raw_color == "help" or raw_color == "list" then
        return true
    end

    local arguments = {}
    for token in string.gmatch(raw_color, "%S+") do
        table.insert(arguments, string.lower(token))
    end

    local primary_argument = arguments[1]
    if primary_argument == nil then
        return true
    end

    local modifier_name = nil
    if arguments[2] == "neon" then
        modifier_name = "neon"
    end

    local numeric_index = tonumber(primary_argument)
    if numeric_index ~= nil then
        local palette_index = math.floor(numeric_index)
        debug_log("Numeric palette index supplied: " .. tostring(palette_index))
        local dinosaur = get_controlled_dinosaur(player_controller)
        debug_log("Resolved controlled dinosaur: " .. tostring(describe_object(dinosaur)))
        local ok, error_message = apply_palette_index_to_dinosaur(dinosaur, palette_index, nil, modifier_name)
        if not ok then
            debug_log("Failed to apply /skin numeric index: " .. tostring(error_message))
        else
            debug_log("Applied palette index " .. tostring(palette_index) .. " from numeric input.")
        end
        return true
    end

    local color_name = resolve_command_color(primary_argument)
    if color_name == nil then
        debug_log("Ignored /skin command with unknown color: " .. tostring(primary_argument))
        return true
    end

    debug_log("Resolved command color '" .. tostring(primary_argument) .. "' -> '" .. tostring(color_name) .. "'.")

    local palette_index = resolve_palette_index(color_name)
    if palette_index == nil then
        debug_log(string.format(
            "No palette entry matched '%s'. Continuing with CustomizerData-only color application.",
            color_name
        ))
    else
        debug_log("Resolved palette index for '" .. tostring(color_name) .. "': " .. tostring(palette_index))
    end

    local dinosaur = get_controlled_dinosaur(player_controller)
    debug_log("Resolved controlled dinosaur: " .. tostring(describe_object(dinosaur)))
    local ok, error_message = apply_palette_index_to_dinosaur(dinosaur, palette_index, color_name, modifier_name)
    if not ok then
        debug_log("Failed to apply /skin command: " .. tostring(error_message))
        return true
    end

    if type(palette_index) == "number" then
        debug_log(string.format("Applied %s%s using palette index %d.", color_name, modifier_name ~= nil and " " .. modifier_name or "", palette_index))
    else
        debug_log(string.format("Applied %s%s using CustomizerData preset.", color_name, modifier_name ~= nil and " " .. modifier_name or ""))
    end
    return true
end

local function extract_chat_text(chat_message_param)
    local chat_message = unwrap(chat_message_param)
    if chat_message == nil then
        return nil
    end

    local message = unwrap(get_property(chat_message, "Message"))
    return to_plain_string(message), chat_message
end

local function extract_message_text(param)
    local message_text, chat_message = extract_chat_text(param)
    if message_text ~= nil and trim(message_text) ~= "" then
        return message_text, chat_message
    end

    local plain_text = to_plain_string(unwrap(param))
    if plain_text ~= nil and trim(plain_text) ~= "" then
        return plain_text, nil
    end

    return nil, nil
end

local function add_runtime_hook_candidate(hook_path)
    if type(hook_path) ~= "string" or hook_path == "" then
        return false
    end

    local normalized = normalize_hook_path(hook_path)
    if normalized == nil or runtime_hook_candidates[normalized] ~= nil then
        return false
    end

    runtime_hook_candidates[normalized] = hook_path
    return true
end

local function is_relevant_runtime_function(full_name)
    if type(full_name) ~= "string" then
        return false
    end

    local lower_name = full_name:lower()
    if string.find(lower_name, "__delegatesignature", 1, true) ~= nil then
        return false
    end

    if string.find(lower_name, "playercontroller", 1, true) == nil then
        return false
    end

    local interesting_suffixes = {
        ":serverexecutechatcommand",
        ":serversay",
        ":parsechatcommand",
        ":say",
        ":sendchatmessage",
        ":receivedchatmessage",
        ":local chat message",
        ":clientreceivechatmessage",
    }

    for _, suffix in ipairs(interesting_suffixes) do
        if string.find(lower_name, suffix, 1, true) ~= nil then
            return true
        end
    end

    return false
end

local function is_relevant_support_function(full_name)
    if full_name == nil then
        return false
    end

    local lower_name = string.lower(full_name)
    local interesting_suffixes = {
        ":clientrestart",
        ":k2_postlogin",
        ":handlestartingnewplayer",
        ":restartplayer",
        ":k2_onrestartplayer",
        ":initializehudforplayer",
        ":spawndefaultpawnfor",
    }

    for _, suffix in ipairs(interesting_suffixes) do
        if string.find(lower_name, suffix, 1, true) ~= nil then
            return true
        end
    end

    return false
end

local function should_trace_enumerated_function(full_name)
    if type(full_name) ~= "string" then
        return false
    end

    local lower_name = string.lower(full_name)
    local owner_markers = {
        "playercontroller",
        "gamemode",
        "bp_playercontroller",
        "tiplayercontroller",
        "aiplayercontroller",
        "iplayercontroller",
        "survivalgamemode",
        "basegamemode",
    }

    local action_markers = {
        "chat",
        "say",
        "message",
        "command",
        "postlogin",
        "restartplayer",
        "startingnewplayer",
        "clientrestart",
        "initializehudforplayer",
        "spawndefaultpawnfor",
    }

    local matched_owner = false
    for _, marker in ipairs(owner_markers) do
        if string.find(lower_name, marker, 1, true) ~= nil then
            matched_owner = true
            break
        end
    end

    if not matched_owner then
        return false
    end

    for _, marker in ipairs(action_markers) do
        if string.find(lower_name, marker, 1, true) ~= nil then
            return true
        end
    end

    return false
end

local function trace_enumerated_function(full_name, struct_obj)
    if not config.log_debug or not should_trace_enumerated_function(full_name) then
        return
    end

    if traced_function_names[full_name] then
        return
    end

    traced_function_names[full_name] = true
    log(string.format(
        "Enumerated function on %s: %s",
        describe_object(struct_obj),
        tostring(full_name)
    ))
end

local function collect_runtime_hooks_from_struct(struct_obj)
    local current_struct = struct_obj
    while current_struct ~= nil do
        if get_valid_class_like_object(current_struct) == nil then
            debug_log(string.format(
                "Skipping runtime controller enumeration for non-class object %s",
                describe_object(current_struct)
            ))
            return
        end

        local ok, err = pcall(function()
            if current_struct.ForEachFunction == nil then
                return
            end

            current_struct:ForEachFunction(function(func)
                local full_name = get_full_name(func)
                trace_enumerated_function(full_name, current_struct)
                if is_relevant_runtime_function(full_name) and add_runtime_hook_candidate(full_name) then
                    log("Discovered runtime hook candidate: " .. full_name)
                end
            end)
        end)

        if not ok then
            debug_log(string.format(
                "Failed to enumerate functions for runtime controller class %s: %s",
                describe_object(current_struct),
                tostring(err)
            ))
            return
        end

        current_struct = get_next_super_struct(current_struct)
    end
end

local function register_dynamic_hooks()
    local registered_any = false

    for _, hook_path in pairs(runtime_hook_candidates) do
        local normalized = normalize_hook_path(hook_path)
        if normalized ~= nil and not registered_chat_hooks[normalized] then
            local callback = chat_hook_callback_cache[normalized]
            if callback == nil then
                callback = function(context, chat_message_param)
                    on_server_say(hook_path, context, chat_message_param)
                end
                chat_hook_callback_cache[normalized] = callback
            end

            local ok, pre_id, post_id = pcall(function()
                return RegisterHook(hook_path, callback)
            end)

            if ok then
                registered_chat_hooks[normalized] = hook_path
                registered_hook = registered_hook or hook_path
                registered_any = true
                log(string.format("Registered runtime hook: %s (pre=%s post=%s)", hook_path, tostring(pre_id), tostring(post_id)))
            else
                debug_log(string.format("Runtime RegisterHook failed for %s: %s", hook_path, tostring(pre_id)))
            end
        end
    end

    if registered_any then
        log_ready_once()
    end

    return registered_any
end

inspect_runtime_controller = function(player_controller, reason, extra_obj)
    if player_controller == nil then
        debug_log(string.format("%s controller inspection skipped because controller was nil.", tostring(reason)))
        return
    end

    local class_obj = get_struct_for_function_scan(player_controller)

    debug_log(string.format(
        "%s controller=%s class=%s extra=%s",
        tostring(reason),
        tostring(get_full_name(player_controller)),
        tostring(get_full_name(class_obj)),
        tostring(get_full_name(extra_obj))
    ))

    if class_obj == nil then
        debug_log("Runtime controller inspection did not resolve a valid class yet.")
        schedule_runtime_controller_retry(player_controller, reason, extra_obj)
        return
    end

    if inspect_runtime_struct(class_obj, tostring(reason) .. "Class", player_controller) then
        return
    end

    debug_log("No runtime chat hook registered from the current PlayerController class yet.")
end

on_server_say = function(hook_path, context, chat_message_param)
    local player_controller = unwrap(context)
    if player_controller == nil then
        debug_log("Hook fired without a valid player controller context.")
        return
    end

    debug_log(string.format(
        "Chat hook fired via %s controller=%s param=%s",
        tostring(hook_path),
        tostring(get_full_name(player_controller)),
        tostring(get_full_name(unwrap(chat_message_param)) or tostring(unwrap(chat_message_param)))
    ))

    local message_text = extract_message_text(chat_message_param)
    if message_text == nil then
        debug_log("Chat hook fired but message text could not be extracted.")
        return
    end

    debug_log("Extracted chat text: " .. tostring(message_text))
    handle_skin_command(player_controller, message_text)
end

local function register_hooks()
    local registered_any = false

    for _, hook_path in ipairs(config.hook_candidates) do
        local normalized = normalize_hook_path(hook_path)
        if normalized ~= nil and not registered_chat_hooks[normalized] then
            local callback = chat_hook_callback_cache[normalized]
            if callback == nil then
                callback = function(context, chat_message_param)
                    on_server_say(hook_path, context, chat_message_param)
                end
                chat_hook_callback_cache[normalized] = callback
            end

            local ok, pre_id, post_id = pcall(function()
                return RegisterHook(hook_path, callback)
            end)

            if ok then
                registered_chat_hooks[normalized] = hook_path
                registered_hook = registered_hook or hook_path
                registered_any = true
                log(string.format("Registered hook: %s (pre=%s post=%s)", hook_path, tostring(pre_id), tostring(post_id)))
            else
                debug_log(string.format("RegisterHook failed for %s: %s", hook_path, tostring(pre_id)))
            end
        end
    end

    if registered_any then
        log_ready_once()
    end

    return registered_any
end

local function on_client_restart(context, new_pawn)
    local player_controller = unwrap(context)
    local pawn = unwrap(new_pawn)
    inspect_runtime_controller(player_controller, "ClientRestart", pawn)
end

local function on_post_login(context, new_player)
    local player_controller = unwrap(new_player)
    inspect_runtime_controller(player_controller, "PostLogin", unwrap(context))
end

local function on_handle_starting_new_player(context, new_player)
    local player_controller = unwrap(new_player)
    inspect_runtime_controller(player_controller, "HandleStartingNewPlayer", unwrap(context))
end

local function on_restart_player(context, new_player)
    local player_controller = unwrap(new_player)
    inspect_runtime_controller(player_controller, "RestartPlayer", unwrap(context))
end

local function on_k2_restart_player(context, new_player)
    local player_controller = unwrap(new_player)
    inspect_runtime_controller(player_controller, "K2_OnRestartPlayer", unwrap(context))
end

local function on_initialize_hud_for_player(context, new_player)
    local player_controller = unwrap(new_player)
    inspect_runtime_controller(player_controller, "InitializeHUDForPlayer", unwrap(context))
end

local function on_spawn_default_pawn_for(context, new_player)
    local player_controller = unwrap(new_player)
    inspect_runtime_controller(player_controller, "SpawnDefaultPawnFor", unwrap(context))
end

local function get_support_callback_for_path(hook_path)
    local lower_name = string.lower(hook_path or "")

    if string.find(lower_name, ":clientrestart", 1, true) ~= nil then
        return on_client_restart, function(pre_id, post_id)
            client_restart_pre_id = pre_id
            client_restart_post_id = post_id
        end
    end

    if string.find(lower_name, ":k2_postlogin", 1, true) ~= nil then
        return on_post_login, nil
    end

    if string.find(lower_name, ":handlestartingnewplayer", 1, true) ~= nil then
        return on_handle_starting_new_player, nil
    end

    if string.find(lower_name, ":restartplayer", 1, true) ~= nil and string.find(lower_name, ":k2_onrestartplayer", 1, true) == nil then
        return on_restart_player, nil
    end

    if string.find(lower_name, ":k2_onrestartplayer", 1, true) ~= nil then
        return on_k2_restart_player, nil
    end

    if string.find(lower_name, ":initializehudforplayer", 1, true) ~= nil then
        return on_initialize_hud_for_player, nil
    end

    if string.find(lower_name, ":spawndefaultpawnfor", 1, true) ~= nil then
        return on_spawn_default_pawn_for, nil
    end

    return nil, nil
end

local function register_support_hook_path(hook_path)
    local normalized = normalize_hook_path(hook_path)
    if normalized == nil or registered_support_hook_paths[normalized] then
        return false
    end

    local callback, on_success = get_support_callback_for_path(hook_path)
    if callback == nil then
        return false
    end

    local ok, pre_id, post_id = pcall(function()
        return RegisterHook(hook_path, callback)
    end)

    if not ok then
        debug_log(string.format("Failed to register support hook: %s", hook_path))
        return false
    end

    if on_success ~= nil then
        on_success(pre_id, post_id)
    end

    registered_support_hook_paths[normalized] = hook_path
    registered_support_callbacks[normalized] = callback
    support_hooks_active = true
    log(string.format("Registered support hook: %s (pre=%s post=%s)", hook_path, tostring(pre_id), tostring(post_id)))
    return true
end

local function collect_support_hooks_from_struct(struct_obj)
    local current_struct = struct_obj
    while current_struct ~= nil do
        if get_valid_class_like_object(current_struct) == nil then
            debug_log(string.format(
                "Skipping runtime support hook discovery for non-class object %s",
                describe_object(current_struct)
            ))
            return
        end

        local ok, err = pcall(function()
            if current_struct.ForEachFunction == nil then
                return
            end

            current_struct:ForEachFunction(function(func)
                local full_name = get_full_name(func)
                trace_enumerated_function(full_name, current_struct)
                local normalized = normalize_hook_path(full_name)
                if is_relevant_support_function(full_name) and normalized ~= nil and not registered_support_hook_paths[normalized] then
                    debug_log("Discovered runtime support hook candidate: " .. full_name)
                    register_support_hook_path(full_name)
                end
            end)
        end)

        if not ok then
            debug_log(string.format(
                "Failed to enumerate functions for runtime support hook discovery on %s: %s",
                describe_object(current_struct),
                tostring(err)
            ))
            return
        end

        current_struct = get_next_super_struct(current_struct)
    end
end

local function inspect_runtime_struct(struct_obj, reason, source_obj)
    if struct_obj == nil then
        debug_log(string.format("%s did not provide a valid runtime struct.", tostring(reason)))
        return false
    end

    local struct_name = get_full_name(struct_obj) or tostring(struct_obj)
    local first_inspection = not inspected_runtime_structs[struct_name]
    inspected_runtime_structs[struct_name] = true

    if first_inspection then
        debug_log(string.format(
            "%s struct=%s source=%s",
            tostring(reason),
            tostring(struct_name),
            tostring(get_full_name(source_obj))
        ))
        log_runtime_object_details(tostring(reason) .. " source", source_obj)
        log_runtime_object_details(tostring(reason) .. " struct", struct_obj)
    end

    collect_support_hooks_from_struct(struct_obj)

    collect_runtime_hooks_from_struct(struct_obj)
    local registered_dynamic = register_dynamic_hooks()

    if registered_dynamic then
        return true
    end

    if first_inspection and not has_registered_chat_hooks() then
        debug_log("No runtime chat hook registered from this struct yet.")
    end

    return false
end

local function poll_runtime_discovery()
    runtime_poll_scheduled = false
    runtime_poll_attempt = runtime_poll_attempt + 1
    local max_attempts = math.max((config.hook_retry_count or 10) * 4, 20)
    local should_log_attempt = runtime_poll_attempt <= 3 or runtime_poll_attempt % 5 == 0

    if should_log_attempt then
        debug_log(string.format("Runtime discovery poll attempt %d/%d.", runtime_poll_attempt, max_attempts))
    end

    local candidates = {
        "/Script/TheIsle.TIPlayerController",
        "/Script/TheIsle.AIPlayerController",
        "/Script/TheIsle.IPlayerController",
        "/Script/Engine.PlayerController",
        "/Script/Engine.GameModeBase",
        "BP_PlayerController",
        "BP_PlayerController_C",
        "Default__BP_PlayerController_C",
        "TIPlayerController",
        "Default__TIPlayerController",
        "/Game/TheIsle/Core/GameModes/BP_SurvivalGameMode.BP_SurvivalGameMode_C",
        "BP_BaseGameMode_C",
        "Default__BP_BaseGameMode_C",
        "BP_SurvivalGameMode_C",
        "Default__BP_SurvivalGameMode_C",
    }

    local discovered_any = false
    for _, candidate in ipairs(candidates) do
        local obj = find_object({ candidate })
        if obj ~= nil then
            discovered_any = true
            if should_log_attempt then
                debug_log(string.format(
                    "Runtime discovery found object candidate '%s' -> %s",
                    tostring(candidate),
                    describe_object(obj)
                ))
                log_runtime_object_details("RuntimePoll candidate=" .. tostring(candidate), obj)
            end

            local struct_obj = get_struct_for_function_scan(obj)
            if struct_obj ~= nil then
                inspect_runtime_struct(struct_obj, "RuntimePollClass", obj)
            elseif should_log_attempt then
                debug_log(string.format(
                    "Runtime discovery candidate '%s' did not resolve to a valid class object.",
                    tostring(candidate)
                ))
            end
        end
    end

    if should_log_attempt and not discovered_any then
        debug_log("Runtime discovery poll found no candidate objects yet.")
    end

    if runtime_poll_attempt >= max_attempts then
        if not discovered_any then
            debug_log("Runtime discovery polling finished without finding a hookable PlayerController class.")
        end
        return
    end

    local delay_ms = config.hook_retry_delay_ms or 1000
    runtime_poll_scheduled = schedule_retained_callback("runtime_poll", delay_ms, poll_runtime_discovery)
    if not runtime_poll_scheduled then
        debug_log("No delayed-action API available for runtime discovery polling.")
    end
end

local function start_runtime_discovery_polling()
    if runtime_poll_scheduled then
        return
    end

    if runtime_poll_attempt == 0 then
        debug_log("Starting runtime discovery polling.")
    end

    poll_runtime_discovery()
end

local function register_support_hooks()
    local support_candidates = {
        "/Script/Engine.PlayerController:ClientRestart",
        "/Script/Engine.GameModeBase:K2_PostLogin",
        "/Script/Engine.GameModeBase:HandleStartingNewPlayer",
        "/Script/Engine.GameModeBase:RestartPlayer",
        "/Script/Engine.GameModeBase:K2_OnRestartPlayer",
        "/Script/Engine.GameModeBase:InitializeHUDForPlayer",
        "/Script/Engine.GameModeBase:SpawnDefaultPawnFor",
    }

    local registered_any = false
    for _, hook_path in ipairs(support_candidates) do
        if register_support_hook_path(hook_path) then
            registered_any = true
        end
    end

    if not registered_any then
        log("Failed to register any support hook.")
    end

    return registered_any
end

try_register_hooks = function()
    hook_attempt = hook_attempt + 1

    local registered_static = register_hooks()

    if support_hooks_active then
        if not waiting_for_runtime_discovery then
            waiting_for_runtime_discovery = true
            if has_registered_chat_hooks() then
                debug_log("Static chat hooks registered. Continuing runtime PlayerController inspection for alternate chat paths.")
            else
                debug_log("Static hook lookup failed. Waiting for PlayerController runtime inspection via support hooks.")
            end
        end
        if config.enable_runtime_discovery or not has_registered_chat_hooks() then
            start_runtime_discovery_polling()
        end
        if registered_static then
            return
        end
    end

    if hook_attempt >= (config.hook_retry_count or 1) then
        if not has_registered_chat_hooks() then
            log("Failed to register any hook. Check the hook path and your UE4SS Lua API version.")
        end
        return
    end

    local delay_ms = config.hook_retry_delay_ms or 1000
    debug_log(string.format("Hook attempt %d failed, retrying in %dms.", hook_attempt, delay_ms))

    if schedule_with_delay(delay_ms, try_register_hooks) then
        return
    end

    debug_log("No delayed-action API available for hook retries.")
end

log("Lua mod loaded.")
log("startup: calling register_support_hooks()")
local support_boot_ok, support_boot_err = pcall(register_support_hooks)
log(string.format("startup: register_support_hooks() returned ok=%s err=%s", tostring(support_boot_ok), tostring(support_boot_err)))
log("startup: calling try_register_hooks()")
local try_hooks_ok, try_hooks_err = pcall(try_register_hooks)
log(string.format("startup: try_register_hooks() returned ok=%s err=%s", tostring(try_hooks_ok), tostring(try_hooks_err)))

