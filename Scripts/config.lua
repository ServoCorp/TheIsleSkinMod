return {
    command = "/skin",
    log_debug = false,
    preserve_variation = true,
    set_all_sections = true,
    enable_runtime_discovery = false,
    -- Dynamic lookup queries ISkinPaletteFunctionLibrary at runtime so colour names
    -- like "Blue" resolve automatically without needing explicit fallback indices.
    enable_dynamic_palette_lookup = true,
    hook_retry_count = 10,
    hook_retry_delay_ms = 1500,

    -- Explicit ESkinPaletteColorIndex numeric fallbacks (0-based, see TheIsle_enums.hpp).
    -- Use "/skin <number>" in-game to test which index gives which colour, then fill
    -- these in. Dynamic lookup will try the game's own palette names first.
    fallback_palette_index = {
        blue   = 17,
        red    = nil,
        purple = nil,
        pink   = nil,
        green  = nil,
        black  = nil,
        white  = nil,
    },

    -- Colour aliases accepted by the command.  The canonical name (key) is also used
    -- when doing substring matching against FSkinPaletteColorData.Name at runtime.
    color_aliases = {
        blue   = { "blue", "cobalt", "navy" },
        red    = { "red", "crimson", "scarlet" },
        purple = { "purple", "violet", "indigo" },
        pink   = { "pink", "magenta", "rose" },
        green  = { "green", "lime", "emerald", "olive" },
        black  = { "black", "dark", "midnight" },
        white  = { "white", "ivory", "pale", "light" },
        orange = { "orange", "amber", "copper" },
        yellow = { "yellow", "gold", "golden" },
        brown  = { "brown", "tan", "beige" },
        grey   = { "grey", "gray", "silver" },
    },

    -- Hook candidates in priority order.  The SDK confirms the class is IPlayerController.
    hook_candidates = {
        "/Script/TheIsle.IPlayerController:ServerSay",
        "Function /Script/TheIsle.IPlayerController:ServerSay",
        "/Script/TheIsle.IPlayerController:ParseChatCommand",
        "Function /Script/TheIsle.IPlayerController:ParseChatCommand",
        "/Script/TheIsle.IPlayerController:Say",
        "Function /Script/TheIsle.IPlayerController:Say",
        -- Legacy / alternate class-name guesses kept as fallback
        "/Script/TheIsle.TIPlayerController:ServerSay",
        "/Script/TheIsle.TIPlayerController:ParseChatCommand",
        "/Script/TheIsle.AIPlayerController:ServerSay",
        "/Script/TheIsle.AIPlayerController:ParseChatCommand",
    },
}
