return {
    command = "/skin",
    log_debug = true,
    preserve_variation = true,
    set_all_sections = true,

    -- If dynamic palette-name lookup fails on your build, set these to explicit
    -- ESkinPaletteColorIndex numeric values from TheIsle_enums.hpp.
    fallback_palette_index = {
        blue = nil,
        red = nil,
        purple = nil,
        pink = nil,
        green = nil,
        black = nil,
        white = nil,
    },

    -- Aliases the command accepts. The first value is also used when trying
    -- dynamic palette-name lookup against FSkinPaletteColorData.Name.
    color_aliases = {
        blue = { "blue" },
        red = { "red" },
        purple = { "purple", "violet" },
        pink = { "pink" },
        green = { "green" },
        black = { "black" },
        white = { "white" },
    },

    -- UE4SS hook candidates. The native class path is the primary target.
    hook_candidates = {
        "/Script/TheIsle.IPlayerController:ServerSay",
    },
}
