local Device = require("device")
local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local DataStorage = require("datastorage")
local Font = require("ui/font")
local FontList = require("fontlist")
local IconWidget = require("ui/widget/iconwidget")
local Menu = require("ui/widget/menu")
local TextWidget = require("ui/widget/textwidget")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputDialog = require("ui/widget/inputdialog")
local LineWidget = require("ui/widget/linewidget")
local ScrollHtmlWidget = require("ui/widget/scrollhtmlwidget")
local Size = require("ui/size")
local SpinWidget = require("ui/widget/spinwidget")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Event = require("ui/event")
local util = require("util")
local T = require("ffi/util").template
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local Notification = require("ui/widget/notification")
-- Load plugin-local modules directly from this plugin's directory and cache
-- them under a plugin-scoped package.loaded key so generic filenames like
-- "updater", "l10n", or "engine" cannot collide with other installed plugins
-- (e.g. AI_Dictionary.koplugin also ships an updater.lua).
local function requireLocal(name)
	local key = "floatingdictionary." .. name
	if package.loaded[key] == nil then
		local dir = (debug.getinfo(1, "S").source or ""):match("^@(.*/)") or ""
		package.loaded[key] = assert(dofile(dir .. name .. ".lua"))
	end
	return package.loaded[key]
end
local L10n = requireLocal("l10n")
local _ = L10n.gettext
-- OTA updater: checks GitHub Releases for a newer version and installs it.
-- See addToMainMenu below ("Check for updates").
local Updater = requireLocal("updater")
-- Note: NetworkMgr (used to gate Wikipedia/Translate behind a working
-- connection -- see runAction/runSmallMenuAction/onActionButton below) is
-- deliberately required locally inside each of those functions instead of
-- once here at module scope: this file's main chunk is already at
-- LuaJIT's 200-local-variable ceiling, so one more top-level `local` fails
-- to load with "main function has more than 200 local variables". A local
-- require inside a function costs nothing extra (require caches the
-- module in package.loaded after the first call).

-- FastDict: in-process StarDict engine used to answer instant dictionary
-- lookups (see the "FastDict" section near the end of this file). Pure
-- LuaJIT module, no unconditional KOReader dependency of its own.
requireLocal("dictzip")
requireLocal("stardict")
local engine_mod = requireLocal("engine")

-- WordReview: "Palabra recordada" -- per-book spaced-repetition-style word
-- review shown automatically when a book is opened (see the "Word review"
-- section near the end of this file). Self-contained module so it can be
-- extended independently of the popup/cascade code above.
local WordReview = requireLocal("wordreview")

local Screen = Device.screen

-- Declared up-front (before FloatingDictAnim below) so that
-- FloatingDictAnim.isEnabled() closes over this actual local instead of
-- accidentally reading a global of the same name (which would always be
-- nil, making the animations toggle silently no-op).
local SETTING_ANIMATIONS_ENABLED = "floatingdictionary_animations_enabled"

-- Buttons registered by other plugins (e.g. X-Ray) via the modern
-- ReaderDictionary:addToDictButtons API, keyed by spec.id. Shared at
-- module level (not per FloatingDictionary instance) because the patch in
-- patchDictionary() below is only ever installed once per app run, same
-- reasoning as fastdict_shared further down this file. Read by
-- discoverExternalButtons(), written by the addToDictButtons patch.
local modern_plugin_buttons_shared = {}

-- =============================================================================
-- Embedded page-turn "wipe" animation (adapted from the standalone
-- `2-Page-turn-animation.lua` patch), self-contained so this plugin does not
-- depend on that patch being installed separately.
--
-- Only the minimum needed is monkey-patched onto Screen/UIManager, and only
-- once (idempotent guard below), so re-loading this plugin is safe. The
-- actual animation is only ever triggered when *this* plugin explicitly
-- arms it (via FloatingDictAnim.animateShow/animateClose helpers below),
-- so it never fires for unrelated page turns or other UI.
-- =============================================================================
local FloatingDictAnim = {}

if not UIManager._floatingdictionary_repaint_patched then
	UIManager._floatingdictionary_repaint_patched = true

	local userpatch = require("userpatch")
	local dbg = require("dbg")

	-- Framebuffer snapshot + explicit swipe-state setters, same as the patch.
	if not Screen.beforePaint then
		Screen.beforePaint = function(self)
			if not self.painting then
				self.painting = true
				if self.swipe_animations then
					if self.saved_bb then self.saved_bb:free() end
					self.saved_bb = self.bb:copy()
				end
			end
		end
	end

	if not Screen.afterPaint then
		Screen.afterPaint = function(self)
			self.painting = false
		end
	end

	if not Screen.setSwipeAnimations then
		Screen.setSwipeAnimations = function(self, enabled)
			self.swipe_animations = enabled
		end
	end

	if not Screen.setSwipeDirection then
		Screen.setSwipeDirection = function(self, direction)
			self.swipe_forward = direction
		end
	end

	local orig_repaint = UIManager._repaint
	local refresh_methods = userpatch.getUpValue(orig_repaint, "refresh_methods")
	local update_dither = userpatch.getUpValue(orig_repaint, "update_dither")

	local FLOATINGDICT_ANIM_STEPS = 10

	UIManager._repaint = function(self)
		local dirty = false
		local dithered = false

		local start_idx = 1
		for i = #self._window_stack, 1, -1 do
			if self._window_stack[i].widget.covers_fullscreen then
				start_idx = i
				break
			end
		end

		for i = start_idx, #self._window_stack do
			local window = self._window_stack[i]
			local widget = window.widget
			if dirty or self._dirty[widget] then
				Screen:beforePaint()
				widget:paintTo(Screen.bb, window.x, window.y, self._dirty[widget])
				self._dirty[widget] = nil
				dirty = true
				if widget.dithered then
					dithered = true
				end
			end
		end

		for _, refreshfunc in ipairs(self._refresh_func_stack) do
			local refreshtype, region, dither = refreshfunc()
			dither = update_dither(dither, dithered)
			if refreshtype then
				self:_refresh(refreshtype, region, dither)
			end
		end
		self._refresh_func_stack = {}

		if dirty and not self._refresh_stack[1] then
			logger.dbg("no refresh got enqueued. Will do a partial full screen refresh, which might be inefficient")
			self:_refresh("partial")
		end

		-- === software swipe animation (armed only by FloatingDictAnim) ===
		local software_animate = false
		if Screen.swipe_animations then
			local is_mtk = Screen.device and Screen.device.isMTK and Screen.device:isMTK()
			if not is_mtk then
				software_animate = true
			end
		end

		if software_animate then
			Screen.swipe_animations = false
			local saved_bb = Screen.saved_bb
			Screen.saved_bb = nil
			if saved_bb then
				local new_bb = Screen.bb:copy()
				local steps = FLOATINGDICT_ANIM_STEPS
				local screen_w = Screen.bb:getWidth()
				local screen_h = Screen.bb:getHeight()
				local swipe_forward = Screen.swipe_forward
				local prev_dx = 0

				for i = 1, steps do
					local progress = i / steps
					local dx = math.floor(screen_w * progress)
					local strip_w = dx - prev_dx

					if swipe_forward then
						Screen.bb:blitFrom(saved_bb, 0, 0, 0, 0, screen_w - dx, screen_h)
						Screen.bb:blitFrom(new_bb, screen_w - dx, 0, screen_w - dx, 0, dx, screen_h)

						if i < steps then
							if strip_w > 0 then
								Screen:refreshUI(screen_w - dx, 0, strip_w, screen_h)
								self:yieldToEPDC(40000)
							end
						else
							Screen:refreshUI(0, 0, screen_w, screen_h)
						end
					else
						Screen.bb:blitFrom(new_bb, 0, 0, 0, 0, dx, screen_h)
						Screen.bb:blitFrom(saved_bb, dx, 0, dx, 0, screen_w - dx, screen_h)

						if i < steps then
							if strip_w > 0 then
								Screen:refreshUI(prev_dx, 0, strip_w, screen_h)
								self:yieldToEPDC(40000)
							end
						else
							Screen:refreshUI(0, 0, screen_w, screen_h)
						end
					end

					prev_dx = dx
				end

				local kept_refreshes = {}
				for _, refresh in ipairs(self._refresh_stack) do
					if refresh.mode == "full" then
						table.insert(kept_refreshes, refresh)
					end
				end
				self._refresh_stack = kept_refreshes

				new_bb:free()
				saved_bb:free()
			end
		end
		-- === end software swipe animation ===

		for _, refresh in ipairs(self._refresh_stack) do
			refresh.dither = update_dither(refresh.dither, dithered)
			if not Screen.hw_dithering then
				refresh.dither = nil
			end
			dbg:v("triggering refresh", refresh)
			refresh_methods[refresh.mode](Screen,
				refresh.region.x, refresh.region.y,
				refresh.region.w, refresh.region.h,
				refresh.dither)
		end

		if dirty then
			Screen:afterPaint()
		end

		self._refresh_stack = {}
		self.refresh_counted = false
	end
end

-- Whether the user has animations enabled. Defaults to on (matches the
-- plugin's previous, always-on behaviour) so upgrading users see no change
-- until they explicitly opt out via the menu option.
function FloatingDictAnim.isEnabled()
	return G_reader_settings:nilOrTrue(SETTING_ANIMATIONS_ENABLED)
end

-- Arms the wipe animation (direction = true for left-to-right, false for
-- right-to-left) and shows the widget. Falls back to a plain UIManager:show
-- if the device can't do the software animation, or if animations have been
-- disabled by the user in the plugin settings.
function FloatingDictAnim.animateShow(widget, forward)
	if FloatingDictAnim.isEnabled()
		and Device.canDoSwipeAnimation and Device:canDoSwipeAnimation() and Screen.setSwipeAnimations then
		Screen:setSwipeDirection(forward)
		Screen:setSwipeAnimations(true)
	end
	UIManager:show(widget)
end

-- Arms the wipe animation and closes the widget. No-ops the animation (but
-- still closes the widget, instantly) when animations are disabled.
function FloatingDictAnim.animateClose(widget, forward)
	if FloatingDictAnim.isEnabled()
		and Device.canDoSwipeAnimation and Device:canDoSwipeAnimation() and Screen.setSwipeAnimations then
		Screen:setSwipeDirection(forward)
		Screen:setSwipeAnimations(true)
	end
	UIManager:close(widget)
end

-- =============================================================================
-- Embedded fancy highlight styles (adapted from the standalone
-- `2-fancy-highlight-styles.lua` patch), merged directly into this plugin so
-- it is fully self-contained: no separate file needs to live in
-- koreader/patches for the extra styles (Solid medium, Solid light, Dotted,
-- Diagonal, Grid, Outline thick, Crosshatch) to be available.
--
-- This section only teaches KOReader how to *draw* highlights in the new
-- styles and registers their names in the style picker (ReaderHighlight
-- .getHighlightStyles()). It does not touch text selection, hold/hold_pan
-- gesture handling, or ReaderHighlight's own highlight-creation logic in any
-- way, so it cannot interfere with word-selection (dictionary lookup) or
-- phrase-selection (highlight) behaviour elsewhere in this plugin. Applied
-- once per app run via an idempotent guard, same pattern as the embedded
-- page-turn animation above, so re-loading this plugin (e.g. switching
-- documents) is safe.
--
-- The line-thickness values below are the only user-facing "settings" this
-- patch has. They live in a module-level table (LINE_THICKNESS, defined
-- here so the addToMainMenu() code further down in this file can read/edit
-- them and persist changes via G_reader_settings), instead of being locals
-- trapped inside the pcall below. This is purely a relocation of where the
-- numbers live so they can be exposed as a Floating Dictionary submenu
-- entry; the drawing logic and default values are unchanged.
-- =============================================================================
local SETTING_FANCY_HIGHLIGHT_THICKNESS = "floatingdictionary_fancy_highlight_thickness"

local FANCY_HIGHLIGHT_STYLE_LIST = {
	{ _("Crosshatch"),        "crosshatch" },
	{ _("Dash underline"),    "dash_underline" },
	{ _("Diagonal"),          "diagonal" },
	{ _("Dotted"),            "dotted_fill" },
	{ _("Dotted underline"),  "dotted_underline" },
	{ _("Double underline"),  "double_underline" },
	{ _("Fine underline"),    "fine_underline" },
	{ _("Grid"),              "grid" },
	{ _("Outline thick"),     "outline_thick" },
	{ _("Plain underline"),   "plain_underline" },
	{ _("Solid light"),       "solid_light" },
	{ _("Solid medium"),      "solid_medium" },
	{ _("Thick underline"),   "thick_underline" },
	{ _("Wavy fill"),         "wavy_fill" },
	{ _("Wavy underline"),    "wavy_underline" },
}

-- Default thickness (in pixels) for each fancy highlight style's
-- line/border/pattern stroke.
local FANCY_HIGHLIGHT_THICKNESS_DEFAULTS = {
	solid_medium    = 2,  -- unused (solid fill has no stroke), kept for menu symmetry
	solid_light     = 2,  -- unused (solid fill has no stroke), kept for menu symmetry
	dotted_fill     = 2,  -- diameter of each dot in the fill pattern
	diagonal        = 2,  -- thickness of each diagonal line (user-adjustable: thin<->thick)
	grid            = 2,  -- thickness of each grid line (user-adjustable: thin<->thick)
	outline_thick   = 3,  -- thickness of the outline border
	crosshatch      = 1,  -- thickness of each crosshatch line
	plain_underline  = 2,  -- thickness of the plain underline
	dash_underline   = 2,  -- thickness of each dash
	thick_underline  = 4,  -- thickness of the thick underline
	dotted_underline = 2,  -- diameter of each dot
	double_underline = 2,  -- thickness of each of the two underlines
	fine_underline   = 1,  -- thickness of the fine underline
	wavy_underline   = 2,  -- thickness of the wave line (bottom only)
	wavy_fill        = 1,  -- thickness of the wave lines (filled band)
}

-- Loads any previously saved thickness overrides, falling back to defaults
-- for anything not yet saved. Shared table, read by the drawer function
-- below and read/written by the Floating Dictionary menu.
local function loadFancyHighlightThickness()
	local saved = (G_reader_settings and G_reader_settings:readSetting(SETTING_FANCY_HIGHLIGHT_THICKNESS)) or {}
	local thickness = {}
	for style_id, default_value in pairs(FANCY_HIGHLIGHT_THICKNESS_DEFAULTS) do
		thickness[style_id] = saved[style_id] or default_value
	end
	return thickness
end

if not UIManager._floatingdictionary_fancy_highlight_thickness then
	UIManager._floatingdictionary_fancy_highlight_thickness = loadFancyHighlightThickness()
end
local LINE_THICKNESS = UIManager._floatingdictionary_fancy_highlight_thickness

local function saveFancyHighlightThickness()
	if G_reader_settings then
		G_reader_settings:saveSetting(SETTING_FANCY_HIGHLIGHT_THICKNESS, LINE_THICKNESS)
	end
end

-- Styles this plugin lets the user darken/lighten independently of
-- thickness (see lineColor in the drawer below, and the
-- getLineDarkness/setLineDarkness/showLineDarknessDialog methods further
-- down). This covers every style built out of strokes/dots -- the 7
-- underline variants plus the fill/hatch styles that are also drawn as
-- lines or dots (crosshatch, the diagonal hatch, dotted fill, the grid,
-- the thick outline, and the wavy fill band). Kept as its own explicit set
-- (rather than inferring "is this a line style" from the style_id name) so
-- it's obvious at a glance exactly which styles get the combined
-- Thickness+Darkness submenu in genMergedHighlightStylesMenu.
-- Deliberately excludes solid_medium/solid_light: those are drawn as a
-- dense/sparse horizontal-stripe fill (see paintBlend below), not a line or
-- dot pattern, so there's nothing here for "darkness" to mean beyond what
-- the stripe density already controls.
local LINE_STYLE_IDS = {
	plain_underline = true,
	dash_underline = true,
	thick_underline = true,
	dotted_underline = true,
	double_underline = true,
	fine_underline = true,
	wavy_underline = true,
	crosshatch = true,
	diagonal = true,
	dotted_fill = true,
	grid = true,
	outline_thick = true,
	wavy_fill = true,
}

-- Reverse lookup (display name -> style id) for the LINE_STYLE_IDS styles,
-- used by genMergedHighlightStylesMenu to recognize which rows in
-- KOReader's own native style picker (captured as native_highlight_sub_items
-- -- see patchHighlightMenu) are one of ours, so it can fold that row's
-- "select this style" action together with its Thickness/Darkness controls
-- into a single per-style submenu instead of listing the same style twice.
local LINE_STYLE_NAME_TO_ID = {}
for _, style in ipairs(FANCY_HIGHLIGHT_STYLE_LIST) do
	if LINE_STYLE_IDS[style[2]] then
		LINE_STYLE_NAME_TO_ID[style[1]] = style[2]
	end
end

-- Setting key kept unchanged from its original "underline_darkness" name so
-- values already saved by earlier versions of this plugin (when only the 7
-- underline styles had this control) keep loading correctly -- it's just a
-- table keyed by style_id, so adding new style_ids to LINE_STYLE_IDS above
-- extends it without touching what's already stored.
local SETTING_LINE_DARKNESS = "floatingdictionary_underline_darkness"

-- 1.0 (solid black) for every line style by default, matching how these
-- looked before this setting existed.
local LINE_DARKNESS_DEFAULT = 1.0
local LINE_DARKNESS_MIN = 0.0
local LINE_DARKNESS_MAX = 1.0
local LINE_DARKNESS_STEP = 0.1

-- Loads any previously saved darkness overrides, falling back to
-- LINE_DARKNESS_DEFAULT for anything not yet saved. Shared table, read by
-- the drawer function above (lineColor) and read/written by the Floating
-- Dictionary menu.
local function loadLineDarkness()
	local saved = (G_reader_settings and G_reader_settings:readSetting(SETTING_LINE_DARKNESS)) or {}
	local darkness = {}
	for style_id, _enabled in pairs(LINE_STYLE_IDS) do
		local value = saved[style_id]
		if type(value) ~= "number" then
			value = LINE_DARKNESS_DEFAULT
		end
		darkness[style_id] = math.max(LINE_DARKNESS_MIN, math.min(LINE_DARKNESS_MAX, value))
	end
	return darkness
end

if not UIManager._floatingdictionary_line_darkness then
	UIManager._floatingdictionary_line_darkness = loadLineDarkness()
end
local LINE_DARKNESS = UIManager._floatingdictionary_line_darkness

local function saveLineDarkness()
	if G_reader_settings then
		G_reader_settings:saveSetting(SETTING_LINE_DARKNESS, LINE_DARKNESS)
	end
end

if not UIManager._floatingdictionary_highlight_styles_patched then
	UIManager._floatingdictionary_highlight_styles_patched = true

	local ok_styles, err_styles = pcall(function()
		local ReaderView = require("apps/reader/modules/readerview")
		local ReaderHighlight = require("apps/reader/modules/readerhighlight")

		-- ─────────────────────────────────────────────────────────────────
		-- ⚙️  SETTINGS -- line thickness is now configurable from the
		-- Floating Dictionary menu (see LINE_THICKNESS above). The other
		-- shape parameters below are still fixed constants, unchanged from
		-- the original standalone patch.
		-- ─────────────────────────────────────────────────────────────────

		-- Stripe gap (pixels) used by the three solid-fill styles: smaller
		-- gap = denser strokes = visually darker fill.
		local SOLID_MEDIUM_GAP = 2
		local SOLID_LIGHT_GAP  = 4

		-- Spacing (pixels between dot centers) for "Dotted" fill.
		local DOTTED_FILL_SPACING = 6

		-- Spacing (pixels between line centers, measured perpendicular to
		-- the line) for the diagonal-hatch style and the crosshatch.
		local DIAGONAL_SPACING  = 7
		local CROSSHATCH_SPACING = 7

		-- Spacing (pixels between grid lines) for the grid style.
		local GRID_SPACING = 7

		-- Length of each dash / gap for "Dash underline", in pixels
		local DASH_UNDERLINE_SIZE = { dash = 8, gap = 4 }

		-- Length of each dot / gap for "Dotted underline", in pixels
		local DOTTED_UNDERLINE_SIZE = { dot = 3, gap = 3 }

		-- Vertical gap (pixels) between the two lines of "Double underline"
		local DOUBLE_UNDERLINE_GAP = 3

		-- Size of one wave cycle for "Wavy underline"/"Wavy fill", in
		-- pixels (width, height)
		local WAVY_SIZE = { w = 7, h = 4 }
		-- Vertical gap between wave cycles when filling a band (Wavy fill)
		local WAVY_FILL_ROW_GAP = 4
		-- ─────────────────────────────────────────────────────────────────

		-- ── Register the new style names so they show up in the style picker ──
		-- Uses the same FANCY_HIGHLIGHT_STYLE_LIST table defined at module
		-- level above (also used by the Floating Dictionary settings menu),
		-- so the two stay in sync automatically instead of listing the 7
		-- styles twice.
		local highlight_styles = ReaderHighlight.getHighlightStyles()

		for _, new_style in ipairs(FANCY_HIGHLIGHT_STYLE_LIST) do
			local already_added = false
			for _, style in ipairs(highlight_styles) do
				if style[2] == new_style[2] then
					already_added = true
					break
				end
			end
			if not already_added then
				table.insert(highlight_styles, new_style)
			end
		end

		-- ── Teach KOReader how to actually draw the new styles ─────────────
		local orig_drawHighlightRect = ReaderView.drawHighlightRect

		local custom_drawers = {
			solid_medium = true,
			solid_light = true,
			dotted_fill = true,
			diagonal = true,
			grid = true,
			outline_thick = true,
			crosshatch = true,
			plain_underline = true,
			dash_underline = true,
			thick_underline = true,
			dotted_underline = true,
			double_underline = true,
			fine_underline = true,
			wavy_underline = true,
			wavy_fill = true,
		}

		ReaderView.drawHighlightRect = function(self, bb, _x, _y, rect, drawer, color, draw_note_mark)
			if not custom_drawers[drawer] then
				-- Not one of ours: fall back to KOReader's normal drawing
				-- (this covers Shade, Invert, Underline, and anything else,
				-- including any drawer this plugin doesn't know about).
				return orig_drawHighlightRect(self, bb, _x, _y, rect, drawer, color, draw_note_mark)
			end

			local x, y, w, h = rect.x, rect.y, rect.w, rect.h
			color = color or Blitbuffer.COLOR_BLACK
			local is_color8 = Blitbuffer.isColor8(color)

			-- Paints with an explicit color instead of the closured "color"
			-- above; paint() below is just this with "color" as the
			-- default, kept so every solid-fill style's call sites don't
			-- need to change. Used directly by the LINE_STYLE_IDS styles so
			-- each one can be painted in its own user-configured darkness
			-- (see lineColor below) without touching the highlight's own
			-- assigned color for anything else (the solid fills, the note
			-- mark indicator, ...).
			local function paintColor(px, py, pw, ph, use_color)
				if is_color8 then
					bb:paintRect(px, py, pw, ph, use_color)
				else
					bb:paintRectRGB32(px, py, pw, ph, use_color)
				end
			end

			local function paint(px, py, pw, ph)
				paintColor(px, py, pw, ph, color)
			end

			-- Maps a style's user-configured 0.0-1.0 darkness (see
			-- LINE_DARKNESS / getLineDarkness/setLineDarkness further down)
			-- to an actual paint color for that line/dot style: 1.0 ->
			-- solid black, 0.0 -> white/invisible, same formula as
			-- getPopupBorderColor uses for the popup border darkness
			-- setting. Grayscale (Color8) screens only -- the vast majority
			-- of e-ink devices -- since blending would need a different,
			-- color-specific formula on RGB32 screens; there, the
			-- highlight's own assigned color is used unmodified so color
			-- highlighting keeps working exactly as before.
			local function lineColor(style_id)
				if not is_color8 then
					return color
				end
				local darkness = LINE_DARKNESS[style_id]
				if type(darkness) ~= "number" then
					darkness = 1.0
				end
				local level = math.floor((1 - darkness) * 255 + 0.5)
				level = math.max(0, math.min(255, level))
				return Blitbuffer.Color8(level)
			end

			-- Outline-drawing helper for Rectangle: draws a border "thick"
			-- pixels wide using the same paintColor() used everywhere else,
			-- so it works on both color8 and RGB32 buffers. use_color
			-- defaults to the highlight's own color, but callers pass a
			-- lineColor() result to make the border darkness-adjustable.
			local function paintBorder(bx, by, bw, bh, thick, use_color)
				use_color = use_color or color
				if bb.paintBorder then
					bb:paintBorder(bx, by, bw, bh, thick, use_color)
				else
					paintColor(bx, by, bw, thick, use_color)                     -- top
					paintColor(bx, by + bh - thick, bw, thick, use_color)         -- bottom
					paintColor(bx, by, thick, bh, use_color)                      -- left
					paintColor(bx + bw - thick, by, thick, bh, use_color)         -- right
				end
			end

			-- Fills (px,py,pw,ph) with "color" so the covered text stays
			-- legible, used by the three solid-fill styles. KOReader's
			-- Blitbuffer has no blendRect/opacity-aware paintRect (calling
			-- those crashes the native reader instead of raising a Lua
			-- error), so instead of faking translucency we vary how dense
			-- the paint is: darker styles use closer-packed horizontal
			-- strokes, lighter styles use sparser ones. Same paint()/color
			-- path as every other style here, just a different density.
			local function paintBlend(px, py, pw, ph, stripe_gap)
				for row = 0, ph - 1, stripe_gap do
					paint(px, py + row, pw, 1)
				end
			end

			-- Draws a full diagonal hatch (single direction, bottom-left to
			-- top-right) across the whole highlight rect. "spacing" is the
			-- perpendicular distance between line centers; "thick" is line
			-- thickness. Lines are drawn as 1px-wide diagonal steps, offset
			-- across the box width, so it works identically on color8 and
			-- RGB32 buffers without needing a native line primitive.
			-- use_color defaults to the highlight's own color; callers pass
			-- a lineColor() result to make the hatch darkness-adjustable.
			local function paintDiagonalHatch(spacing, thick, use_color)
				use_color = use_color or color
				local half = math.floor(thick / 2)
				for offset = -h, w, spacing do
					for i = 0, h - 1 do
						local px = x + offset + i
						local py = y + h - 1 - i
						if px >= x and px < x + w then
							paintColor(px - half, py, thick, 1, use_color)
						end
					end
				end
			end

			-- Draws an evenly-spaced grid (horizontal + vertical lines)
			-- across the whole highlight rect. use_color as above.
			local function paintGrid(spacing, thick, use_color)
				use_color = use_color or color
				for gy = 0, h, spacing do
					paintColor(x, y + math.min(gy, h - thick), w, thick, use_color)
				end
				for gx = 0, w, spacing do
					paintColor(x + math.min(gx, w - thick), y, thick, h, use_color)
				end
			end

			-- Draws an evenly-spaced field of small square dots across the
			-- whole highlight rect. use_color as above.
			local function paintDots(spacing, dot_size, use_color)
				use_color = use_color or color
				for gy = math.floor(spacing / 2), h, spacing do
					for gx = math.floor(spacing / 2), w, spacing do
						paintColor(x + gx, y + gy, dot_size, dot_size, use_color)
					end
				end
			end

			if drawer == "solid_medium" then
				paintBlend(x, y, w, h, SOLID_MEDIUM_GAP)

			elseif drawer == "solid_light" then
				paintBlend(x, y, w, h, SOLID_LIGHT_GAP)

			elseif drawer == "dotted_fill" then
				local thick = LINE_THICKNESS.dotted_fill
				paintDots(DOTTED_FILL_SPACING, thick, lineColor("dotted_fill"))

			elseif drawer == "diagonal" then
				local thick = LINE_THICKNESS.diagonal
				paintDiagonalHatch(DIAGONAL_SPACING, thick, lineColor("diagonal"))

			elseif drawer == "grid" then
				local thick = LINE_THICKNESS.grid
				paintGrid(GRID_SPACING, thick, lineColor("grid"))

			elseif drawer == "outline_thick" then
				local thick = LINE_THICKNESS.outline_thick
				paintBorder(x, y, w, h, thick, lineColor("outline_thick"))

			elseif drawer == "crosshatch" then
				local thick = LINE_THICKNESS.crosshatch
				local c_color = lineColor("crosshatch")
				paintDiagonalHatch(CROSSHATCH_SPACING, thick, c_color)
				-- Second pass, mirrored, to cross the first set of lines.
				for offset = -h, w, CROSSHATCH_SPACING do
					for i = 0, h - 1 do
						local px = x + offset + i
						local py = y + i
						if px >= x and px < x + w then
							local half = math.floor(thick / 2)
							paintColor(px - half, py, thick, 1, c_color)
						end
					end
				end

			elseif drawer == "plain_underline" then
				local thick = LINE_THICKNESS.plain_underline
				local u_color = lineColor("plain_underline")
				paintColor(x, y + h - thick, w, thick, u_color)

			elseif drawer == "dash_underline" then
				local thick = LINE_THICKNESS.dash_underline
				local u_color = lineColor("dash_underline")
				local dash_len, gap_len = DASH_UNDERLINE_SIZE.dash, DASH_UNDERLINE_SIZE.gap
				for i = 0, w, dash_len + gap_len do
					local dw = math.min(dash_len, w - i)
					if dw > 0 then
						paintColor(x + i, y + h - thick, dw, thick, u_color)
					end
				end

			elseif drawer == "thick_underline" then
				local thick = LINE_THICKNESS.thick_underline
				local u_color = lineColor("thick_underline")
				paintColor(x, y + h - thick, w, thick, u_color)

			elseif drawer == "dotted_underline" then
				local thick = LINE_THICKNESS.dotted_underline
				local u_color = lineColor("dotted_underline")
				local dot_len, gap_len = DOTTED_UNDERLINE_SIZE.dot, DOTTED_UNDERLINE_SIZE.gap
				for i = 0, w, dot_len + gap_len do
					local dw = math.min(dot_len, w - i)
					if dw > 0 then
						paintColor(x + i, y + h - thick, dw, thick, u_color)
					end
				end

			elseif drawer == "double_underline" then
				local thick = LINE_THICKNESS.double_underline
				local u_color = lineColor("double_underline")
				-- Bottom line flush with the text baseline, same as the
				-- other underline styles; the second line sits directly
				-- above it, separated by a small fixed gap.
				paintColor(x, y + h - thick, w, thick, u_color)
				paintColor(x, y + h - thick - DOUBLE_UNDERLINE_GAP - thick, w, thick, u_color)

			elseif drawer == "fine_underline" then
				local thick = LINE_THICKNESS.fine_underline
				local u_color = lineColor("fine_underline")
				paintColor(x, y + h - thick, w, thick, u_color)

			elseif drawer == "wavy_underline" then
				local thick = LINE_THICKNESS.wavy_underline
				local u_color = lineColor("wavy_underline")
				local wave_w, wave_h = WAVY_SIZE.w, WAVY_SIZE.h
				local cy = y + h - 2
				for i = 0, w - 1 do
					local dy = math.floor(math.sin(i / wave_w * math.pi) * wave_h + 0.5)
					paintColor(x + i, cy + dy, 1, thick, u_color)
				end

			elseif drawer == "wavy_fill" then
				local thick = LINE_THICKNESS.wavy_fill
				local wf_color = lineColor("wavy_fill")
				local wave_w, wave_h = WAVY_SIZE.w, WAVY_SIZE.h
				local row = 0
				while row < h do
					local cy = y + row + wave_h
					for i = 0, w - 1 do
						local dy = math.floor(math.sin(i / wave_w * math.pi) * wave_h + 0.5)
						local py = cy + dy
						if py < y + h then
							paintColor(x + i, py, 1, thick, wf_color)
						end
					end
					row = row + wave_h * 2 + WAVY_FILL_ROW_GAP
				end
			end

			-- Preserve the little note-mark indicator KOReader draws when a
			-- highlight has an attached note, so that still works normally.
			if self.highlight.note_mark ~= nil and draw_note_mark ~= nil then
				if self.highlight.note_mark == "underline" then
					paint(x, y + h - 1, w, Size.line.medium)
				end
			end
		end
	end)

	if not ok_styles then
		logger.warn("FloatingDictionary: fancy highlight styles failed to load:", err_styles)
	end
end

local FloatingDictionary = WidgetContainer:extend({
	name = "floatingdictionary",
	-- Item 16: the plugin now also loads with no book open (e.g. from the
	-- file browser), so it can offer a small "Word Review" / "Manage saved
	-- words" menu there -- see addToMainMenu below, which shows a much
	-- simpler menu in that case, and init(), which skips all the
	-- reader-only patching when there's no document to patch against.
	is_doc_only = false,
})

-- UI constants ---------------------------------------------------------------

local UI_FONT_FACE = "Noto Sans"
local UI_FONT_SIZE = 20

-- Default card height (fraction of screen height) and the selectable range
-- exposed in the KOReader settings menu. The actual value in effect is
-- read from SETTING_CARD_HEIGHT_RATIO via FloatingDictionary:getCardHeightRatio().
local PANEL_MAX_HEIGHT_RATIO = 0.38
local CARD_HEIGHT_RATIO_MIN = 0.20
local CARD_HEIGHT_RATIO_MAX = 0.70
local MIN_CONTENT_WIDTH = Screen:scaleBySize(120)

local KOREADER_ICON_SIZE = Screen:scaleBySize(24)
local BUTTON_HEIGHT = Screen:scaleBySize(12)
local BUTTON_SEPARATOR_WIDTH = math.max(1, Screen:scaleBySize(1))

-- CARD_RADIUS is still used directly by FloatingDictionaryButtonSettingsPopup
-- (the footer button reorder/show-hide dialog), which is a separate KOReader
-- settings-style surface, not part of the dictionary card itself, so it
-- intentionally stays fixed regardless of which popup style is active.
local CARD_RADIUS = Screen:scaleBySize(14)

-- Popup border thickness/darkness: user-configurable from the settings menu
-- (same SpinWidget dialog KOReader itself uses for things like "Gray
-- highlight opacity"), applied to every dictionary popup card (the main
-- preview card and the footer button-settings card). Thickness is in
-- pixels; darkness is 0.0 (white/invisible) - 1.0 (solid black), converted
-- to a grayscale color via Blitbuffer.Color8 wherever the border is drawn.
local SETTING_POPUP_BORDER_THICKNESS = "floatingdictionary_popup_border_thickness"
local SETTING_POPUP_BORDER_DARKNESS = "floatingdictionary_popup_border_darkness"
local POPUP_BORDER_THICKNESS_DEFAULT = Size.border.thin
local POPUP_BORDER_THICKNESS_MIN = 0
local POPUP_BORDER_THICKNESS_MAX = 10
local POPUP_BORDER_DARKNESS_DEFAULT = 1.0 -- matches the previous fixed Blitbuffer.COLOR_DARK_GRAY look
local POPUP_BORDER_DARKNESS_MIN = 0.0
local POPUP_BORDER_DARKNESS_MAX = 1.0
local POPUP_BORDER_DARKNESS_STEP = 0.1

-- Cascade breadcrumb: a thin strip glued to the top of the card, above the
-- word/definition area, showing the trail of lookups that led to the one
-- currently shown (e.g. "... -> Patas -> Pelo -> ADN -> Vivo -> Hidrocarburo").
-- Its font size/spacing are now per-style (see POPUP_STYLE_LAYOUT); only the
-- arrow/ellipsis glyphs themselves (not style-dependent) stay fixed here.
local BREADCRUMB_ARROW_TEXT = " \xE2\x86\x92 " -- " -> " (U+2192 RIGHTWARDS ARROW)
local BREADCRUMB_ELLIPSIS_TEXT = "..."
-- Hard cap on how many cards a cascade session keeps stacked at once. Once a
-- new lookup would exceed this, the oldest (bottom of the stack) card is
-- dropped to make room, sliding the window forward -- this is what keeps an
-- overeager chain of cross-references ("word -> word -> word -> ...") from
-- growing without bound. The breadcrumb's leading "..." communicates that
-- older steps exist even when they're no longer literally in the stack.
local CASCADE_MAX_DEPTH = 4
local ICON_SEARCH = "appbar.search"
local ICON_SETTINGS = "appbar.settings"
local ICON_PREVIOUS = "chevron.left"
local ICON_NEXT = "chevron.right"

local SETTING_ENABLED = "floatingdictionary_enabled"
local SETTING_VISIBLE_ACTIONS = "floatingdictionary_visible_actions"
local SETTING_ACTIONS_ORDER = "floatingdictionary_actions_order"
local SETTING_SMALL_MENU_BUTTONS = "floatingdictionary_smallmenu_buttons"
-- Per-action custom footer button labels. Only actions that render as a
-- text-fallback button (see getActionIconSpec/getButtonInitial) are
-- affected; an empty/unset entry means "use the default initial letter".
local SETTING_ACTION_CUSTOM_LABELS = "floatingdictionary_action_custom_labels"
-- Per-action custom SVG icon, chosen from floatingdictionary-images/. When
-- set for an action, it takes priority over that action's custom text label
-- (see getActionIconSpec/getActionCustomIcon below); when the referenced
-- file is missing (e.g. deleted after being selected), the button falls
-- back to the text label, then to the default initial letter, exactly as
-- if no icon had ever been chosen.
local SETTING_ACTION_CUSTOM_ICONS = "floatingdictionary_action_custom_icons"
-- Name of the folder (inside the plugin's own directory) the user drops
-- their own .svg files into for use as button icons.
local CUSTOM_ICONS_DIR_NAME = "floatingdictionary-images"

-- Persisted, user-defined display order for *installed dictionaries*
-- (definitions, translations, synonyms, antonyms, etymology, conjugations,
-- pronunciation, usage examples, thesauri, or any other kind KOReader can
-- query). Stored as a plain array of dictionary display names (the same
-- strings returned by getInstalledDictionaryNames/reported in result.dict),
-- most-preferred first. This intentionally does NOT try to auto-classify
-- dictionaries into fixed "kinds": the previous definition/translation-only
-- split doesn't generalize to the many dictionary types users may install,
-- while a plain user-ranked list scales to any number of dictionaries of any
-- type without the plugin ever needing to know what they are. See
-- getDictionaryOrderSetting/moveDictionaryInOrder/genDictionaryOrderMenu and
-- sortResultsByDictionaryOrder below.
local SETTING_DICTIONARY_ORDER = "floatingdictionary_dictionary_order"
local SETTING_SHOW_EXTERNAL_BUTTONS = "floatingdictionary_show_external_buttons"
-- Smart Highlight: when enabled, a 2+ word selection is silently turned into
-- a plain KOReader highlight (no dictionary popup, no FloatingActionMenu,
-- no dialog of any kind) instead of going through this plugin's normal
-- phrase-selection flow. Off by default -- see patchHoldRelease and
-- createSmartHighlight below for where the decision is made and acted on.
local SETTING_SMART_HIGHLIGHT_ENABLED = "floatingdictionary_smart_highlight_enabled"
-- Small menu (FloatingActionMenu -- the compact "Highlight / Add Note / Save
-- for review / ..." card shown next to a selection): its own on/off switch,
-- independent from "Enable Floating Dictionary" (isPreviewEnabled). Turning
-- the dictionary popup off no longer implicitly turns this off too, and vice
-- versa -- a user who only wants the small menu (e.g. to highlight/save
-- words) but not the floating dictionary card, or only wants the dictionary
-- card but not the small menu, can now have either independently. On by
-- default, matching existing behavior for users who never touch this
-- setting. See isSmallMenuEnabled/setSmallMenuEnabled below, and the guard
-- in the patched showDict where this is actually consulted.
local SETTING_SMALL_MENU_ENABLED = "floatingdictionary_small_menu_enabled"
-- Popup text size (an absolute point size from the fixed POPUP_FONT_SIZES
-- list), user-configurable from the settings menu with the same
-- SpinWidget-based picker "Popup border thickness" uses. Replaces the old
-- A+/A- footer buttons, which adjusted a delta off UI_FONT_SIZE instead.
local SETTING_POPUP_FONT_SIZE = "floatingdictionary_popup_font_size"
-- Card height as a fraction of the screen height, user-configurable from the
-- KOReader settings menu so small screens (e.g. 6") and large ones (10"+)
-- can each pick a card size that fits them well. Replaces the old fixed
-- PANEL_MAX_HEIGHT_RATIO constant, which is now only the default value.
local SETTING_CARD_HEIGHT_RATIO = "floatingdictionary_card_height_ratio"
-- Whether the dictionary popup hugs the selected word itself, or always
-- anchors flush to the top/bottom screen edge regardless of where the
-- selection is. The small "Highlight/Add Note" menu is NOT affected: it
-- always stays next to the selection. Both
-- modes still pick top vs. bottom automatically based on which half of the
-- screen the selection is in (see shouldAnchorTop) -- this setting only
-- controls how close to the selection the card lands within that chosen
-- side. "near_word" (default) is the newer hug-the-selection behavior;
-- "screen_edge" restores the older, simpler edge-anchored placement for
-- anyone who prefers a fixed, predictable spot over one that moves with
-- the selection. See getPopupPositionMode/setPopupPositionMode below and
-- the two positioning blocks that read them (FloatingDictionaryPopup's
-- update() and FloatingActionMenu's update()).
local SETTING_POPUP_POSITION_MODE = "floatingdictionary_popup_position_mode"
local POPUP_POSITION_NEAR_WORD = "near_word"
local POPUP_POSITION_SCREEN_EDGE = "screen_edge"
local VALID_POPUP_POSITION_MODES = {
	[POPUP_POSITION_NEAR_WORD] = true,
	[POPUP_POSITION_SCREEN_EDGE] = true,
}
-- Cascading lookups (tapping a cross-reference link inside a definition,
-- which KOReader re-routes through ReaderDictionary:showDict, same as any
-- other lookup) always stack on top of the previous lookup with a
-- breadcrumb trail; this is no longer a user-configurable option.
-- Name (not path) of a font face the user picked from the settings menu to
-- always use in the preview, overriding the book/global-CRE font detection
-- done by getDocFontFamily(). nil/unset means "use the book's font" (default).
local SETTING_FONT_FAMILY = "floatingdictionary_font_family"
-- Translation dictionaries are no longer picked by the user: the plugin
-- auto-detects the looked-up word's language from its own spelling and
-- automatically prefers whichever installed dictionaries look like
-- translation dictionaries for that language pair. See guessWordLanguage()
-- and getTranslationDictionaries() below.

-- NOTE: The previous "Display mode" feature (Personal / Minimal / Full /
-- Language learner) has been removed entirely, along with its setting key,
-- its constants, its generator/menu entry, and every render-path check
-- that consulted it. Footer visibility is now driven solely by
-- isActionVisible()/isShowExternalButtonsEnabled(), and translation-first
-- ordering is no longer toggled per display mode.

-- FastDict: whether instant (in-process) lookups are enabled. When on, the
-- patched ReaderDictionary:rawSdcv (installed by patchFastDict below) tries
-- to answer exact-search lookups itself before sdcv is ever spawned; any
-- fuzzy search, special query syntax, unsupported dictionary, or engine
-- error transparently falls through to the original sdcv path, so enabling
-- this can only ever speed lookups up, never break them.
local SETTING_FASTDICT_ENABLED = "floatingdictionary_fastdict_enabled"

-- =============================================================================
-- Popup style (presentation layer) -------------------------------------------
--
-- Everything above/below this block (cascade logic, button actions,
-- dictionary ordering, FastDict, word review, ...) is pure plugin *logic*
-- and stays completely style-agnostic: it never changes based on which popup
-- style is active. Only two things vary per style, both consulted at render
-- time by FloatingDictionaryPopup/getBaseCss/getDictionaryPanelCss:
--
--   1. LAYOUT  -- native-widget geometry constants (paddings, separator
--      thickness, card radius, breadcrumb treatment, ...), read via
--      getPopupStyleLayout() instead of the old fixed module-level
--      constants.
--   2. CSS     -- the .floatingdictionary-word/-meta/-separator rules
--      injected into the (already-existing) HTML header block, read via
--      getPopupStyleHeaderCss().
--
-- Every current and future popup feature (custom icons/SVGs, letter
-- fallback, button rename/reorder/show-hide, font size, card height, border
-- thickness/darkness, breadcrumb cascade, font family override, ...) is
-- implemented exactly once, upstream of this block, and automatically works
-- under any style: styles only ever change how the same data is drawn, never
-- what data is shown or how it behaves.
-- =============================================================================

local SETTING_POPUP_STYLE = "floatingdictionary_popup_style"
local POPUP_STYLE_CLASSIC = "classic"
local POPUP_STYLE_KOBO = "kobo"
-- "Kindle": word on top, definition body, dictionary source citation last
-- (italic, flush left, hairline rule above it) -- same word/definition/meta
-- *ordering* as Kobo (see the html_body branch in buildPreviewPayload),
-- just with the reference screenshot's own typography instead of Kobo's.
local POPUP_STYLE_KINDLE = "kindle"
local POPUP_STYLE_DEFAULT = POPUP_STYLE_CLASSIC

-- Order here is also the order styles are listed in the settings menu.
local POPUP_STYLES = {
	{ id = POPUP_STYLE_CLASSIC, text = _("Classic") },
	{ id = POPUP_STYLE_KOBO, text = _("Kobo") },
	{ id = POPUP_STYLE_KINDLE, text = _("Kindle") },
}

-- Per-style native-widget layout constants. "classic" reproduces the
-- previous fixed module-level constants exactly (same numbers, just moved
-- into this table), so existing users see zero visual change unless they
-- explicitly switch to Kobo.
local POPUP_STYLE_LAYOUT = {
	[POPUP_STYLE_CLASSIC] = {
		panel_padding_top = Screen:scaleBySize(10),
		panel_padding_bottom = Screen:scaleBySize(6),
		text_button_gap = Screen:scaleBySize(6),
		button_row_separator_width = math.max(1, Screen:scaleBySize(1.5)),
		button_row_separator_gap = 0,
		content_padding_left = Screen:scaleBySize(18),
		content_padding_right = Screen:scaleBySize(14),
		card_outer_side_margin = Screen:scaleBySize(10),
		card_outer_bottom_margin = Screen:scaleBySize(10),
		card_radius = Screen:scaleBySize(14),
		breadcrumb_font_size = 15,
		breadcrumb_gap = Screen:scaleBySize(4),
		breadcrumb_bottom_margin = Screen:scaleBySize(4),
		breadcrumb_separator_color = Blitbuffer.COLOR_GRAY,
		body_separator_color = Blitbuffer.COLOR_GRAY,
		-- Classic footer: buttons stretch to justify/fill the whole row
		-- width, exactly as before.
		button_layout_mode = "justify",
	},
	[POPUP_STYLE_KOBO] = {
		-- Kobo's reference layout: tight/flush margins, a hairline rule
		-- directly under the headword block, a fully square (radius 0) card,
		-- and a rule sitting flush against the icon toolbar so the vertical
		-- button separators visually continue it (same "flush divider"
		-- technique the classic style already uses, just with Kobo's own
		-- metrics).
		panel_padding_top = Screen:scaleBySize(8),
		panel_padding_bottom = Screen:scaleBySize(2),
		text_button_gap = Screen:scaleBySize(8),
		button_row_separator_width = math.max(1, Screen:scaleBySize(1)),
		button_row_separator_gap = 0,
		content_padding_left = Screen:scaleBySize(20),
		content_padding_right = Screen:scaleBySize(18),
		card_outer_side_margin = Screen:scaleBySize(6),
		card_outer_bottom_margin = Screen:scaleBySize(6),
		-- Fully rectangular card: no rounded corners at all.
		card_radius = 0,
		breadcrumb_font_size = 14,
		breadcrumb_gap = Screen:scaleBySize(6),
		breadcrumb_bottom_margin = Screen:scaleBySize(2),
		breadcrumb_separator_color = Blitbuffer.COLOR_LIGHT_GRAY,
		body_separator_color = Blitbuffer.COLOR_LIGHT_GRAY,
		-- Kobo's reference footer: small, natural-sized icon buttons packed
		-- together and left-aligned, with empty space left over on the
		-- right, instead of stretching to fill the row (see
		-- button_layout_mode == "compact_left" in makeButtons).
		button_layout_mode = "compact_left",
		-- Kobo's buttons read noticeably smaller/tighter than Classic's.
		button_height_scale = 0.72,
		button_icon_scale = 0.8,
		-- Horizontal gap between compact buttons (Classic instead uses a
		-- full-height hairline separator between every button; Kobo has no
		-- separators at all in the reference image, just even spacing).
		button_compact_gap = Screen:scaleBySize(14),
	},
	[POPUP_STYLE_KINDLE] = {
		-- Roomier top padding than Classic/Kobo: the reference screenshot
		-- gives the headword its own clear band before the definition
		-- starts, with no visible rule directly under it (the separator
		-- between word and body is effectively invisible -- see
		-- getPopupStyleHeaderCss below -- only the one above the source
		-- citation at the very bottom is actually drawn).
		panel_padding_top = Screen:scaleBySize(12),
		panel_padding_bottom = Screen:scaleBySize(6),
		text_button_gap = Screen:scaleBySize(8),
		button_row_separator_width = math.max(1, Screen:scaleBySize(1.5)),
		button_row_separator_gap = 0,
		content_padding_left = Screen:scaleBySize(20),
		content_padding_right = Screen:scaleBySize(18),
		-- Full-bleed, screen-edge-docked panel (see the reference
		-- screenshot): no side/bottom inset at all, unlike Classic/Kobo's
		-- floating card. Combined with getPopupPositionMode() forcing
		-- "screen_edge" for this style, and top_border_only below (a single
		-- rule along the top edge instead of a border on all four sides),
		-- this reads as a bottom-docked sheet spanning the full screen
		-- width rather than a card floating near the selection.
		card_outer_side_margin = 0,
		card_outer_bottom_margin = 0,
		-- Square corners, like the reference screenshot's card.
		card_radius = 0,
		-- Draw only a single rule along the very top edge instead of a
		-- border on all four sides (see the FrameContainer construction in
		-- FloatingDictionaryPopup:init, which reads this flag).
		top_border_only = true,
		breadcrumb_font_size = 14,
		breadcrumb_gap = Screen:scaleBySize(4),
		breadcrumb_bottom_margin = Screen:scaleBySize(2),
		breadcrumb_separator_color = Blitbuffer.COLOR_LIGHT_GRAY,
		body_separator_color = Blitbuffer.COLOR_LIGHT_GRAY,
		-- Footer buttons kept exactly as configured by the user (icons,
		-- order, external-plugin buttons, ...); the reference image's own
		-- footer is a fixed tab bar with no equivalent in this plugin's
		-- button system, so this style only changes typography/ordering,
		-- never the footer's behavior. Classic's stretch-to-fill layout
		-- reads closest to the reference's flush-left/flush-right feel.
		button_layout_mode = "justify",
	},
}

local function getPopupStyleLayout(style_id)
	return POPUP_STYLE_LAYOUT[style_id] or POPUP_STYLE_LAYOUT[POPUP_STYLE_DEFAULT]
end

-- Per-style CSS for the header block (.floatingdictionary-word/-meta/
-- -separator) that buildPreviewPayload already generates as HTML -- this is
-- the *only* place the popup's word/dictionary-name/definition typography
-- differs between styles; the surrounding HTML/data pipeline is identical.
local function getPopupStyleHeaderCss(style_id)
	if style_id == POPUP_STYLE_KOBO then
		return [[
.floatingdictionary-word {
    font-size: 1.55em;
    font-weight: bold;
    line-height: 1.2;
    font-style: italic;
}
.floatingdictionary-word-counter {
    font-size: 0.6em;
    font-weight: normal;
    font-style: normal;
    color: #666;
    margin-left: 0.2em;
}
.floatingdictionary-separator {
    border-top: 1px solid #bbb;
    margin: 0.15em 0 0.5em 0;
}
.floatingdictionary-meta {
    margin-top: 0.9em;
    font-size: 0.68em;
    color: black;
    font-style: italic;
    letter-spacing: 0.01em;
}
]]
	end

	if style_id == POPUP_STYLE_KINDLE then
		return [[
.floatingdictionary-word {
    /* Same size as the definition body -- not enlarged -- matching the
       reference screenshot, where the bold headword reads at the same
       "porte" (size) as the rest of the entry. */
    font-size: 1em;
    font-weight: bold;
    line-height: 1.3;
}
.floatingdictionary-word-pron {
    /* The phonetic pronunciation (e.g. "/ˌəndərˈgō/"), pulled out of the
       dictionary's own entry (see extractLeadingPronunciation) and placed
       right after the headword, on the same line, exactly like the
       reference screenshot -- normal weight, not italic, slightly muted. */
    font-weight: normal;
    font-style: normal;
    font-size: 0.85em;
    color: #444;
    margin-left: 0.5em;
}
.floatingdictionary-word-counter {
    font-size: 0.6em;
    font-weight: normal;
    font-style: normal;
    color: #666;
    margin-left: 0.2em;
}
/* No visible rule between the headword and the definition body, matching
   the reference screenshot (the only rule Kindle draws sits above the
   source citation at the very bottom -- see .floatingdictionary-meta). */
.floatingdictionary-separator {
    border-top: none;
    margin: 0.2em 0 0.3em 0;
}
/* Dictionary-source citation, pushed to the very end of the card (same
   word/definition/meta ordering as Kobo -- see buildPreviewPayload), styled
   as a small plain byline with a hairline rule above it, flush left, the
   way the reference screenshot cites "Oxford Dictionary of English" under
   the definition -- no italics, no underline. */
.floatingdictionary-meta {
    margin-top: 0.8em;
    padding-top: 0.5em;
    border-top: 1px solid #ccc;
    font-size: 0.72em;
    font-style: normal;
    text-decoration: none;
    color: #333;
}
/* Definition body: part-of-speech labels (adj./n./v., already marked up by
   most dictionaries as <b> or <i>) read as bold italic; ordinary body text
   is italic throughout, and nested sub-senses get a small indent -- the
   overall serif/italic "print dictionary" feel of the reference image. */
.floatingdictionary-body, .floatingdictionary-body p, .floatingdictionary-body li {
    font-style: italic;
}
.floatingdictionary-body b, .floatingdictionary-body strong {
    font-style: italic;
}
.floatingdictionary-body ol, .floatingdictionary-body ul {
    margin: 0.2em 0 0.2em 1.1em;
    padding: 0;
}
.floatingdictionary-body li {
    margin-bottom: 0.35em;
}
.floatingdictionary-body li li {
    margin-left: 0.6em;
    font-size: 0.95em;
}
]]
	end

	-- Classic (default): identical to the CSS previously hardcoded directly
	-- inside getBaseCss/getDictionaryPanelCss.
	return [[
.floatingdictionary-word {
    font-size: 1.18em;
    font-weight: bold;
    line-height: 1.15;
}
.floatingdictionary-meta {
    margin-top: 0.08em;
    font-size: 0.78em;
    color: black;
    font-style: italic;
    letter-spacing: 0.02em;
    text-transform: uppercase;
}
.floatingdictionary-separator {
    border-top: 1px solid #ddd;
    margin: 0.35em 0 0.4em 0;
}
]]
end

-- Popup text size: a fixed, user-chosen point size (not a delta off
-- UI_FONT_SIZE). Selectable from the settings menu (see
-- showPopupFontSizeDialog), same SpinWidget-based picker used for "Popup
-- border thickness", but stepping through this fixed list of predefined
-- sizes rather than a continuous range. Footer buttons keep scaling
-- proportionally to whatever size is chosen, same as before.
local POPUP_FONT_SIZES = { 12, 16, 20, 22, 24, 26, 28, 30, 34, 38, 44 }
local POPUP_FONT_SIZE_DEFAULT = UI_FONT_SIZE

local ACTION_HIGHLIGHT = "highlight"
local ACTION_SEARCH_BOOK = "search_book"
local ACTION_WIKIPEDIA = "wikipedia"
local ACTION_VOCABULARY = "vocabulary"
local ACTION_TRANSLATE = "translate"
local ACTION_NAV_PREV = "nav_prev"
local ACTION_NAV_NEXT = "nav_next"
local ACTION_EXTERNAL = "external_plugins"

-- Order here is also the default order buttons are drawn in the footer
-- (the user can reorder and hide them from the gear-icon settings popup).
-- "kind" marks the few entries that aren't plain toggleable dictionary
-- actions: the dictionary-navigation arrows and the external-plugins group
-- each need special handling when the footer is actually built.
-- ACTION_VOCABULARY now drives the unified "Save for review" button: saving
-- always records the word in this book's own Word Review list, and --
-- transparently, as part of that same save -- also mirrors it into the
-- Vocabulary Builder plugin whenever that plugin is installed (see
-- FloatingDictionary:addSelectionToWordReview below). There is deliberately
-- no separate "Add to vocabulary builder" button anymore: from the user's
-- perspective there is only one save action, and it always ends up in both
-- places at once instead of forcing a choice between them.
local ACTIONS = {
	{ id = ACTION_NAV_PREV, label = _("Previous result"), short_label = _("Prev"), kind = "nav_prev" },
	{ id = ACTION_HIGHLIGHT, label = _("Highlight"), short_label = _("Highlight") },
	{ id = ACTION_SEARCH_BOOK, label = _("Fulltext search"), short_label = _("Search") },
	{ id = ACTION_WIKIPEDIA, label = _("Wikipedia"), short_label = _("Wiki") },
	{ id = ACTION_VOCABULARY, label = _("Save for review"), short_label = _("Save") },
	{ id = ACTION_TRANSLATE, label = _("Translate"), short_label = _("Translate") },
	{ id = ACTION_EXTERNAL, label = _("Buttons from other plugins"), short_label = "+", kind = "external" },
	{ id = ACTION_NAV_NEXT, label = _("Next result"), short_label = _("Next"), kind = "nav_next" },
}

local ACTION_BY_ID = {}
for _, action in ipairs(ACTIONS) do
	ACTION_BY_ID[action.id] = action
end

-- Actions selectable for the small "Highlight / Add Note" style selection
-- menu (FloatingActionMenu, see below). This is NOT a full duplicate of
-- ACTIONS/ACTION_BY_ID anymore: the small menu's candidate list
-- (getSmallMenuCandidateActions) is built from THREE sources --
--   1. The text buttons from ACTIONS (no `kind`), reusing the exact same
--      ids (ACTION_HIGHLIGHT, ACTION_WIKIPEDIA, ...) and the exact same
--      "Buttons shown in preview" visibility (isActionVisible) as the
--      footer, so there is only one place that decides whether e.g.
--      Translate is enabled at all -- not two drifting copies of it.
--   2. External buttons from other plugins ("Other plugins" /
--      getExternalActions), same "ext:" ids and same visibility rules as
--      the footer.
--   3. This SMALL_MENU_ACTIONS registry, which now only holds actions with
--      NO footer/preview equivalent: Add Note. This is the small menu's own
--      additional logic.
-- See runSmallMenuAction below for the matching dispatch of all three kinds.
local SMALL_MENU_ACTION_ADD_NOTE = "sm_add_note"
-- "label" is the descriptive text shown in the settings menu (where
-- there's room to be clear); "short_label" is what actually renders on
-- the small selection-menu button itself, kept deliberately short so it
-- never gets clipped even at a modest card width. Highlight/Wikipedia/
-- Translate/Search/Save-for-review are NOT listed here anymore -- they
-- come from ACTIONS via getSmallMenuCandidateActions instead, see the
-- comment above this registry.
local SMALL_MENU_ACTIONS = {
	{ id = SMALL_MENU_ACTION_ADD_NOTE, label = _("Add Note"), short_label = _("Note") },
}

local SMALL_MENU_ACTION_BY_ID = {}
for _, action in ipairs(SMALL_MENU_ACTIONS) do
	SMALL_MENU_ACTION_BY_ID[action.id] = action
end

-- How much surrounding text to capture as "context" when the user saves a
-- word for review (see FloatingDictionary:getSelectionContext below): a
-- hard cap on the resulting string's length so one long selection can never
-- bloat a book's wordreview_history.lua.
local WORD_REVIEW_CONTEXT_MAX_CHARS = 300
-- Wider word budget used purely as a search window for the sentence-
-- boundary trimming getSelectionContext performs below: enough words on
-- each side to comfortably reach the previous/next sentence boundary even
-- around long sentences, while the trimming itself (not this constant)
-- decides where the returned context actually starts/ends.
local WORD_REVIEW_CONTEXT_SEARCH_WORDS = 40

-- The small menu can show at most 5 buttons at once; if the user enables
-- more than that in settings, they must also choose which 5 (and in what
-- order) actually show. Enforced strictly both in the settings menu (the
-- UI refuses to enable a 6th) and again when the Small Menu itself is
-- rendered (see showFloatingActionMenuForSelection).
local SMALL_MENU_MAX_BUTTONS = 5
-- Default ids reuse the real ACTIONS ids (ACTION_HIGHLIGHT, ACTION_VOCABULARY,
-- ...), exactly like every other small-menu candidate coming from ACTIONS --
-- see the comment above SMALL_MENU_ACTIONS.
local SMALL_MENU_DEFAULT_BUTTONS = {
	ACTION_HIGHLIGHT,
	SMALL_MENU_ACTION_ADD_NOTE,
	ACTION_VOCABULARY,
}

-- Text-fallback footer buttons (used when no icon file is available) show
-- only the capitalized first letter of the label by default, so they always
-- fit the narrow button width regardless of translation length (e.g.
-- "Highlight" -> "H") instead of being clipped mid-word. The user can
-- override this per-button with their own short text from "Buttons shown in
-- preview" -- see getActionButtonLabel/getActionIconSpec below; an empty or
-- reset field simply falls back to this same initial-letter behavior.
local function getButtonInitial(text)
	if type(text) ~= "string" or text == "" then
		return "?"
	end
	return text:sub(1, 1):upper()
end

local PLUGIN_ICON_EXTENSIONS = { ".svg", ".png" }
local PLUGIN_ICON_CANDIDATES = {
	[ACTION_HIGHLIGHT] = { "highlight", "floatingdictionary.highlight" },
	[ACTION_WIKIPEDIA] = { "wikipedia", "floatingdictionary.wikipedia" },
	[ACTION_VOCABULARY] = { "vocabulary", "floatingdictionary.vocabulary" },
	[ACTION_TRANSLATE] = { "translate", "floatingdictionary.translate" },
}

-- Small helpers --------------------------------------------------------------

local function trim(text)
	return tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

-- Turns a (usually sdcv-produced) HTML definition into a short, plain-text
-- string suitable for storing outside this plugin -- specifically, as the
-- definition text shown in this plugin's own Word Review context. No
-- longer used for Vocabulary Builder itself (see mirrorWordToVocabBuilder
-- further down): that plugin now captures its own context directly via the
-- native "WordLookedUp" event, the same as its own "Add to vocabulary
-- builder" button does. Same block-tag-to-newline + tag-stripping +
-- entity-decoding approach already used by FloatingDictionaryPopup:
-- estimateHtmlContentHeight, kept here as a small standalone helper since
-- this needs the resulting *text*, not just its height.
local function htmlToPlainText(html, max_chars)
	if not html or html == "" then
		return ""
	end

	local text = html
	text = text:gsub("<%s*br%s*/?%s*>", "\n")
	text = text:gsub("<%s*/?%s*p[^>]*>", "\n")
	text = text:gsub("<%s*/?%s*div[^>]*>", "\n")
	text = text:gsub("<%s*/?%s*li[^>]*>", "\n")
	text = text:gsub("<%s*/?%s*h[1-6][^>]*>", "\n")
	text = text:gsub("<[^>]+>", "")
	text = text:gsub("&nbsp;", " ")
	text = text:gsub("&amp;", "&")
	text = text:gsub("&lt;", "<")
	text = text:gsub("&gt;", ">")
	text = text:gsub("&quot;", '"')
	text = text:gsub("&#39;", "'")
	-- Collapse runs of blank lines/whitespace down to single spaces: this is
	-- meant to read as one compact definition string, not a formatted block.
	text = text:gsub("%s+", " ")
	text = trim(text)

	if max_chars and #text > max_chars then
		text = text:sub(1, max_chars)
	end

	return text
end

-- Compact header for a dictionary card: a single word/short selection is
-- shown in full, but anything longer (e.g. a whole selected paragraph) is
-- cut down to just its first two words followed by "...", so the header
-- always stays a single short line regardless of how much text was
-- selected. Examples: "The Count...", "Once upon...".
local function truncateHeaderText(text)
	text = trim(text)
	if text == "" then
		return text
	end

	local tokens = {}
	for token in text:gmatch("%S+") do
		table.insert(tokens, token)
		if #tokens >= 3 then
			break -- only ever need to know "more than 2" plus the first 2
		end
	end

	if #tokens <= 2 then
		return text
	end

	return tokens[1] .. " " .. tokens[2] .. "..."
end

-- Kobo-style selection classification -----------------------------------
--
-- Kobo's own e-reader dictionary shows the definition popup directly when
-- the user selects a single word (or a hyphenated/compound word, still one
-- token), but falls back to a "Highlight / Add Note / Search" context menu
-- the moment the selection spans more than one word. This counts the
-- whitespace-separated tokens in the *raw selected text* (not the resolved
-- dictionary headword) to replicate that exact split: hyphenated compounds
-- like "well-known" stay a single token since they contain no whitespace.
--
-- Punctuation-only artifacts around a genuinely single selected word (a
-- trailing period from "end of sentence.", an opening quote, etc.) must not
-- accidentally count as a second "word", so tokens are stripped of leading/
-- trailing punctuation before being counted, and any token that ends up
-- empty after stripping is discarded rather than counted.
local function countSelectionWords(text)
	text = trim(text)
	if text == "" then
		return 0
	end

	local count = 0
	for token in text:gmatch("%S+") do
		local stripped = token:gsub("^[%p]+", ""):gsub("[%p]+$", "")
		if stripped ~= "" then
			count = count + 1
		end
	end

	return count
end

-- true when the given selection should be treated as a Kobo-style "phrase"
-- (2+ words) rather than a single dictionary-lookup word.
local function isPhraseSelection(text)
	return countSelectionWords(text) > 1
end

-- Decides whether a floating card anchored to the selection should float
-- near the top of the screen instead of the bottom. This matters when the
-- highlighted selection sits in the lower part of the screen: a
-- bottom-anchored card would land right on top of the very text the user
-- just selected. Used both by the dictionary definition popup and by
-- FloatingActionMenu (the Highlight/Add Note card for a phrase selection),
-- which anchors to the *opposite* edge from whichever edge this returns for
-- the dictionary card, so the two never overlap.
--
-- Lives here, next to isPhraseSelection/countSelectionWords, rather than
-- near where it's actually consumed further down the file: it only depends
-- on Screen (already a module-level local at the very top of the file), and
-- showFloatingActionMenuForSelection -- defined well above showPreview --
-- already needs to call it. A Lua `local function` is only visible after its
-- own declaration, so it has to sit above every call site, not just above
-- the one (showPreview) it originally shipped next to.
local function shouldAnchorTop(boxes)
	if type(boxes) ~= "table" or #boxes == 0 then
		return false
	end

	local selection_bottom
	for _, box in ipairs(boxes) do
		if type(box) == "table" and box.y and box.h then
			local box_bottom = box.y + box.h
			if not selection_bottom or box_bottom > selection_bottom then
				selection_bottom = box_bottom
			end
		end
	end

	if not selection_bottom then
		return false
	end

	-- If the selection's lowest edge is already past the screen midpoint,
	-- a bottom-anchored card (which sits in that same lower half) would
	-- very likely cover it. Anchor to the top instead in that case.
	return selection_bottom > (Screen:getHeight() / 2)
end

local function fileExists(path)
	if not path or path == "" then
		return false
	end

	local file = io.open(path, "rb")
	if file then
		file:close()
		return true
	end

	return false
end

local function copyTable(value, seen)
	if type(value) ~= "table" then
		return value
	end

	seen = seen or {}
	if seen[value] then
		return seen[value]
	end

	local copy = {}
	seen[value] = copy

	for key, item in pairs(value) do
		copy[copyTable(key, seen)] = copyTable(item, seen)
	end

	return copy
end

local function htmlEscape(text)
	text = tostring(text or "")
	text = text:gsub("&", "&amp;")
	text = text:gsub("<", "&lt;")
	text = text:gsub(">", "&gt;")
	text = text:gsub('"', "&quot;")
	return text
end

local function looksLikeHtml(text)
	return tostring(text or ""):find("<%s*[%a/][^>]*>") ~= nil
end

local function plainTextToHtml(text)
	text = htmlEscape(text)
	text = text:gsub("\r\n", "\n"):gsub("\r", "\n")
	text = text:gsub("\n\n+", "</p><p>"):gsub("\n", "<br/>")
	return "<p>" .. text .. "</p>"
end

local function normalizeDictionaryHtml(definition)
	definition = tostring(definition or "")

	if definition == "" then
		return "<p>" .. htmlEscape(_("No definition.")) .. "</p>"
	end

	if looksLikeHtml(definition) then
		return definition
	end

	return plainTextToHtml(definition)
end

local function appendStyleAttr(attrs, style)
	attrs = attrs or ""

	if attrs:find("style%s*=") then
		return attrs:gsub('style%s*=%s*"([^"]*)"', 'style="%1; ' .. style .. '"', 1)
	end

	return attrs .. ' style="' .. style .. '"'
end

-- Fallback HTML normalization ------------------------------------------------
-- Used only when a dictionary result does not provide its own CSS. Some
-- dictionaries use heading tags for long grammatical forms; without CSS these
-- headings become too large in the preview panel.

local dictionary_class_styles = {
	hw = "font-size:1.15em; font-weight:bold;",
	ctx = "font-size:0.85em; font-style:italic;",
	pron = "font-size:0.9em;",
	gr = "font-size:0.85em; font-style:italic;",
	use = "font-size:0.85em; font-style:italic;",
	ge = "font-size:0.85em; font-style:italic;",
	la = "font-size:0.85em; font-style:italic;",
	d = "font-size:0.85em;",
	num = "font-size:0.95em; font-weight:bold;",
	rm = "font-size:1em; font-weight:bold;",
	s1 = "display:block; margin:0.15em 0 0.35em 0;",
	ib = "display:block; margin:0.25em 0 0.45em 0.8em; font-size:0.92em;",
	ql = "display:inline;",
	q = "display:inline;",
	a = "font-size:0.9em; font-weight:bold;",
	w = "font-size:0.9em; font-style:italic;",
	phg = "display:block; margin-top:0.6em; font-size:0.95em;",
	sub = "display:block; margin-left:0.8em; margin-top:0.15em;",
	et = "display:block; margin-top:0.5em; font-size:0.92em;",
	xr = "font-style:italic;",
}

local function buildStyleFromClassList(classes)
	local style_parts = {}

	for class_name in tostring(classes or ""):gmatch("%S+") do
		if dictionary_class_styles[class_name] then
			table.insert(style_parts, dictionary_class_styles[class_name])
		end
	end

	if #style_parts == 0 then
		return nil
	end

	return table.concat(style_parts, " ")
end

local function normalizeHeadingTags(html)
	html = html:gsub("<%s*[hH][1-6]([^>]*)>", function(attrs)
		return "<div"
			.. appendStyleAttr(attrs, "font-size:1em; line-height:1.25; margin:0.35em 0 0.25em 0; font-weight:normal;")
			.. ">"
	end)

	return html:gsub("</%s*[hH][1-6]%s*>", "</div>")
end

local function normalizeDictionaryClasses(html)
	return html:gsub('(<%w+)([^>]-class%s*=%s*"([^"]*)"[^>]*)(>)', function(tag, attrs, classes, close)
		local style = buildStyleFromClassList(classes)
		if style then
			return tag .. appendStyleAttr(attrs, style) .. close
		end
		return tag .. attrs .. close
	end)
end

local function normalizeDictionaryLists(html)
	html = html:gsub("<%s*[uU][lL]([^>]*)>", function(attrs)
		return "<ul" .. appendStyleAttr(attrs, "margin:0.25em 0 0.35em 1.1em; padding:0;") .. ">"
	end)

	html = html:gsub("<%s*[oO][lL]([^>]*)>", function(attrs)
		return "<ol" .. appendStyleAttr(attrs, "margin:0.25em 0 0.35em 1.1em; padding:0;") .. ">"
	end)

	return html:gsub("<%s*[lL][iI]([^>]*)>", function(attrs)
		return "<li" .. appendStyleAttr(attrs, "margin:0.18em 0;") .. ">"
	end)
end

local function shouldNormalizeFloatingDictionaryHtml(html)
	return html:find("<%s*[hH][1-6]")
		or html:find('class%s*=%s*"hw"')
		or html:find('class%s*=%s*"pron"')
		or html:find('class%s*=%s*"ctx"')
		or html:find('class%s*=%s*"ib"')
		or html:find('class%s*=%s*"ql"')
		or html:find('class%s*=%s*"phg"')
end

local function normalizeFloatingDictionaryHtml(definition)
	local html = normalizeDictionaryHtml(definition)

	if not shouldNormalizeFloatingDictionaryHtml(html) then
		return html
	end

	html = normalizeHeadingTags(html)
	html = normalizeDictionaryClasses(html)
	return normalizeDictionaryLists(html)
end

-- Kindle style only: the reference screenshot shows the phonetic
-- pronunciation ("/ˌəndərˈgō/") on the very same line as the bold headword,
-- e.g. "undergo /ˌəndərˈgō/". Many StarDict entries already carry that
-- pronunciation themselves, as a <span class="pron">...</span> (or similar)
-- right at the start of the entry, immediately after the headword. The
-- actual extraction helper (extractLeadingPronunciation, which pulls the
-- first such span out of the body so it isn't shown twice, and returns its
-- plain text) is declared as a *nested* local inside
-- FloatingDictionary:buildPreviewPayload below, the one place that needs
-- it, rather than as its own top-level local here: this file's main chunk
-- is already right at LuaJIT's 200-local-per-function ceiling, and nested
-- locals don't count against that budget.

-- CSS ------------------------------------------------------------------------

-- Mirrors the approach used by xray_ui.lua: prefer the font family of the
-- book currently open (as tracked by ReaderFont), then fall back to the
-- user's global CRE font setting, and finally to our own UI default.
local function getDocFontFamily(plugin)
	if G_reader_settings then
		local override = G_reader_settings:readSetting(SETTING_FONT_FAMILY)
		if override and override ~= "" then
			return override
		end
	end
	if plugin and plugin.ui and plugin.ui.font then
		local family = plugin.ui.font.font_face
		if family and family ~= "" then
			return family
		end
	end
	if G_reader_settings then
		local family = G_reader_settings:readSetting("cre_font_family")
		if family and family ~= "" then
			return family
		end
	end
	return nil
end

-- Resolves the book's font family to an actual Font face object, for widgets
-- that need a real bitmap face (e.g. TextWidget-based buttons) rather than a
-- CSS font-family string. Mirrors the getFontSafe() approach in xray_ui.lua.
local function getDocFontFace(plugin, size)
	local font_family = getDocFontFamily(plugin)

	if font_family and font_family ~= "" then
		local ok, credoc = pcall(require, "document/credocument")
		if ok and credoc and credoc.engineInit then
			local ok2, cre = pcall(credoc.engineInit, credoc)
			if ok2 and cre and cre.getFontFaceFilenameAndFaceIndex then
				local filename, faceindex = cre.getFontFaceFilenameAndFaceIndex(font_family)
				if not filename then
					filename, faceindex = cre.getFontFaceFilenameAndFaceIndex(font_family, nil, true)
				end
				if filename then
					local face_ok, face = pcall(Font.getFace, Font, filename, size, faceindex)
					if face_ok and face then
						return face
					end
				end
			end
		end
	end

	return Font:getFace("cfont", size)
end

-- MuPDF (which renders our HTML popup body) silently ignores a plain
-- `font-family: 'Some Font'` CSS rule unless that exact name happens to be
-- one MuPDF already knows internally — this is a documented MuPDF
-- limitation (naming a system font by name in CSS doesn't work), confirmed
-- against KOReader's own HtmlBoxWidget behaviour. The only reliable way to
-- get an arbitrary CRE-known font to actually render is to declare it via
-- @font-face with `src: url(...)` pointing straight at its file on disk,
-- then reference that alias instead of the real font name. Same technique
-- the community's 2-custom-ui-fonts.lua patch uses for dictionary popups.
local FONT_FACE_ALIAS = "FloatingDictionaryFace"

local function buildFontFaceCss(font_family)
	if not font_family or font_family == "" then
		return nil
	end

	local ok, credoc = pcall(require, "document/credocument")
	if not ok or not credoc or not credoc.engineInit then
		return nil
	end
	local ok2, cre = pcall(credoc.engineInit, credoc)
	if not ok2 or not cre or not cre.getFontFaceFilenameAndFaceIndex then
		return nil
	end

	local ok3, base_filename = pcall(cre.getFontFaceFilenameAndFaceIndex, font_family)
	if not ok3 or not base_filename then
		ok3, base_filename = pcall(cre.getFontFaceFilenameAndFaceIndex, font_family, nil, true)
	end
	if not ok3 or not base_filename then
		return nil
	end

	local seen = { [base_filename] = true }
	local css = "@font-face { font-family: '" .. FONT_FACE_ALIAS .. "'; src: url('" .. base_filename .. "') }\n"

	-- Also register the bold/italic/bold-italic variants under the same
	-- alias when CRE actually has separate files for them, so the popup's
	-- bold word title and any <em>/<strong> in the definition still look
	-- right instead of only ever using the regular weight.
	local variants = {
		{ bold = false, italic = true, style = "; font-style: italic" },
		{ bold = true, italic = false, style = "; font-weight: bold" },
		{ bold = true, italic = true, style = "; font-weight: bold; font-style: italic" },
	}
	for _, v in ipairs(variants) do
		local ok4, path = pcall(cre.getFontFaceFilenameAndFaceIndex, font_family, v.bold, v.italic)
		if ok4 and path and not seen[path] then
			seen[path] = true
			css = css .. "@font-face { font-family: '" .. FONT_FACE_ALIAS .. "'; src: url('" .. path .. "')" .. v.style .. " }\n"
		end
	end

	return css
end

-- Resolves a font family name to what should actually be written into CSS
-- `font-family` rules: the @font-face block (or "" if none could be built)
-- plus the name to reference (the alias if the block was built, otherwise
-- the original name/fallback, which at least keeps prior behaviour for
-- whatever cases buildFontFaceCss can't resolve).
local function resolveCssFont(font_family)
	local face_css = buildFontFaceCss(font_family)
	if face_css then
		return face_css, FONT_FACE_ALIAS
	end
	return "", font_family or UI_FONT_FACE
end

local function getBaseCss(font_family, style_id)
	local face_css, face = resolveCssFont(font_family)
	return face_css .. [[
@page {
    margin: 0;
    font-family: ']] .. face .. [[';
}
body {
    margin: 0;
    padding: 0;
    line-height: 1.3;
    font-family: ']] .. face .. [[';
}
p, h1, h2, h3, h4, h5, h6, ol, ul, dl, dd {
    margin: 0;
}
ul, ol {
    padding-left: 1.1em;
}
a {
    color: black;
}
]] .. getPopupStyleHeaderCss(style_id)
end

local FALLBACK_CSS = getBaseCss(nil, POPUP_STYLE_DEFAULT)

local function hasDictionaryCss(result)
	return result and result.css and result.css ~= "" and looksLikeHtml(result.definition)
end

local function getDictionaryPanelCss(result, font_family, style_id)
	local css_justify = G_reader_settings:nilOrTrue("dict_justify") and "text-align: justify;" or ""
	local face_css, face = resolveCssFont(font_family)

	local css = face_css .. [[
@page {
    margin: 0;
    font-family: ']] .. face .. [[';
}
body {
    margin: 0;
    padding: 0;
    line-height: 1.3;
    font-family: ']] .. face .. [[';
]] .. css_justify .. [[
}
blockquote, dd {
    margin: 0 1em;
}
ol, ul, menu {
    margin: 0;
    padding: 0 1.7em;
}
a {
    color: black;
}
]] .. getPopupStyleHeaderCss(style_id)

	if result and result.css and result.css ~= "" then
		css = css .. "\n" .. result.css
	end

	return css
end

-- Height estimation ----------------------------------------------------------

-- Button helpers -------------------------------------------------------------
-- ButtonTable only supports icons from KOReader's global icon search path.
-- This small button keeps the same visual structure but can also render an
-- SVG/PNG from this plugin's own icons/ folder via IconWidget's file field.

local PreviewButton = InputContainer:extend({
	text = nil,
	icon = nil,
	icon_file = nil,
	face = nil, -- optional Font face for the text fallback label; defaults to cfont
	disabled = false, -- greys the icon out and makes the tap a no-op
	width = nil,
	-- When true (and width is nil), the button sizes itself to its actual
	-- icon/label size plus padding instead of falling back to the fixed
	-- 80px slot width below. Used by the Kobo footer's compact, naturally-
	-- sized, left-packed buttons.
	auto_width = false,
	-- When true, a text label is NEVER truncated with "...": if the label is
	-- wider than the slot it was given (width), the button simply grows to
	-- fit the whole text instead of clipping it.
	no_truncate = false,
	height = Screen:scaleBySize(48),
	icon_width = KOREADER_ICON_SIZE,
	icon_height = KOREADER_ICON_SIZE,
	align = "center", -- "center" (default, used for footer icons) or "left" (text rows)
	bold = true, -- text-label buttons are bold by default; pass false for a plain-weight label
	fgcolor = nil, -- optional explicit text color for a text-fallback label (e.g. the Kindle
	              -- style's inactive tabs); falls back to the disabled/normal default below
	callback = nil,
	show_parent = nil,
})

function PreviewButton:init()
	-- Borderless buttons: keep the touch area, but remove the visible
	-- button frame so the footer looks like a native icon toolbar.
	local bordersize = 0
	local padding_h = Size.padding.button
	local padding_v = Size.padding.button
	local auto_width = self.width == nil and self.auto_width
	-- With auto_width there is deliberately NO outer width yet: the label's
	-- own natural size decides it below. (The previous expression
	-- `self.width or (auto_width and nil) or 80px` always evaluated to the
	-- fixed 80px fallback when auto_width was true, because `x and nil` is
	-- always nil -- which capped the label's max_width at ~80px and is the
	-- real cause of custom Button Text showing up as "Tradu...".)
	local outer_w
	if not auto_width then
		outer_w = self.width or Screen:scaleBySize(80)
	end
	local outer_h = self.height or Screen:scaleBySize(48)
	-- With an explicit/fallback width, size the label to fit inside it as
	-- before. With auto_width, there's no outer_w yet -- the label's own
	-- natural size *is* inner_w, computed just below once the label exists.
	local inner_w = outer_w and math.max(1, outer_w - 2 * bordersize - 2 * padding_h) or nil
	local inner_h = math.max(1, outer_h - 2 * bordersize - 2 * padding_v)
	local label
	local is_text_label = not self.icon_file and not self.icon

	if self.icon_file then
		label = IconWidget:new({
			file = self.icon_file,
			width = self.icon_width,
			height = self.icon_height,
			alpha = true,
			is_icon = true,
			-- Very light gray when there's nothing to do, full black/solid
			-- once the action becomes available again.
			dim = self.disabled,
		})
	elseif self.icon then
		label = IconWidget:new({
			icon = self.icon,
			width = self.icon_width,
			height = self.icon_height,
			alpha = true,
			dim = self.disabled,
		})
	else
		label = TextWidget:new({
			text = self.text or "",
			face = self.face or Font:getFace("cfont", UI_FONT_SIZE),
			bold = self.bold,
			max_width = (not self.no_truncate) and inner_w or nil,
			fgcolor = self.fgcolor or (self.disabled and Blitbuffer.COLOR_LIGHT_GRAY or nil),
		})
	end

	-- no_truncate: the label was built without any max_width, so if it turns
	-- out wider than the slot, grow the slot to the label instead of ever
	-- clipping the end of the text.
	if self.no_truncate and is_text_label and not auto_width and inner_w then
		local natural = label:getSize()
		if natural and natural.w and natural.w > inner_w then
			inner_w = natural.w
			outer_w = inner_w + 2 * bordersize + 2 * padding_h
		end
	end

	if auto_width then
		-- Natural size: whatever the icon/text label actually measures at,
		-- no stretching to a fixed slot width.
		local label_size = label:getSize()
		inner_w = math.max(1, (label_size and label_size.w or 0))
		outer_w = inner_w + 2 * bordersize + 2 * padding_h
	end

	self.label_widget = label

	local content
	if self.align == "left" and is_text_label then
		-- Pad the label out to the full row width with an invisible span
		-- instead of centering it, so text (like a row's name/checkbox)
		-- hugs the left edge while the row itself still reserves the same
		-- fixed width as any other chip next to it.
		local label_size = label:getSize()
		local spacer_width = math.max(0, inner_w - (label_size and label_size.w or 0))
		content = CenterContainer:new({
			dimen = Geom:new({ w = inner_w, h = inner_h }),
			HorizontalGroup:new({
				label,
				HorizontalSpan:new({ width = spacer_width }),
			}),
		})
	else
		content = CenterContainer:new({
			dimen = Geom:new({ w = inner_w, h = inner_h }),
			label,
		})
	end

	self.frame = FrameContainer:new({
		show_parent = self.show_parent,
		bordersize = bordersize,
		background = Blitbuffer.COLOR_WHITE,
		padding_left = padding_h,
		padding_right = padding_h,
		padding_top = padding_v,
		padding_bottom = padding_v,
		content,
	})

	self.dimen = self.frame:getSize()
	self[1] = self.frame
	self.ges_events = {
		TapSelectButton = {
			GestureRange:new({
				ges = "tap",
				range = self.dimen,
			}),
		},
	}
end

function PreviewButton:onTapSelectButton()
	if self.disabled then
		return true
	end
	if self.callback then
		self.callback()
	end
	return true
end

-- Breadcrumb word: a bare tappable label (no border/background/padding),
-- used for each clickable step of the cascade breadcrumb trail. The last
-- word in the trail is rendered bold and passed no callback (it's the
-- current lookup, not a place to go "back" to).
local BreadcrumbWord = InputContainer:extend({
	text = nil,
	face = nil,
	bold = false,
	fgcolor = nil, -- optional explicit text color; used by the Kindle style's tab
	              -- row (see makeKindleTabsRow) to gray out the inactive tabs
	callback = nil,
})

function BreadcrumbWord:init()
	local label = TextWidget:new({
		text = self.text or "",
		face = self.face,
		bold = self.bold,
		fgcolor = self.fgcolor,
	})
	self.label_widget = label
	self.dimen = label:getSize()
	self[1] = label

	if self.callback then
		self.ges_events = {
			TapBreadcrumbWord = {
				GestureRange:new({ ges = "tap", range = self.dimen }),
			},
		}
	end
end

function BreadcrumbWord:onTapBreadcrumbWord()
	if self.callback then
		self.callback()
	end
	return true
end

-- Preview popup --------------------------------------------------------------

local FloatingDictionaryPopup = InputContainer:extend({
	-- KOReader's UIManager:sendEvent only ever delivers a gesture event to
	-- the single topmost window in the stack, PLUS any widget flagged
	-- is_always_active (checked next, top to bottom) -- everything else
	-- never sees the event at all, no matter what the topmost widget's own
	-- handler returns. Since FloatingActionMenu (the small "Highlight / Add
	-- Note" style menu) is shown as its own separate top-level window
	-- *above* this one whenever it's visible, this dictionary card would
	-- otherwise never receive swipe-to-change-dictionary or
	-- hold-to-select-text gestures while that menu is open. Flagging this
	-- is_always_active is the mechanism KOReader itself provides for
	-- exactly this ("listen for events even when not on top"; see e.g.
	-- VirtualKeyboard) and has no effect at all in the common case where
	-- this popup already IS the topmost window (it's handled on the first,
	-- normal pass then, before this flag would ever come into play).
	is_always_active = true,
	html_body = nil,
	css = nil,
	html_resource_directory = nil,
	dialog = nil,
	doc_font_size = Screen:scaleBySize(18),
	button_face = nil, -- resolved Font face matching the book's typeface, used for text-fallback buttons
	button_icon_size = nil, -- scaled with A+/A-; falls back to KOREADER_ICON_SIZE
	button_row_height = nil, -- scaled with A+/A-; falls back to BUTTON_HEIGHT
	open_button_settings_callback = nil, -- called after closing, from the gear button
	open_callback = nil,
	actions = nil, -- ordered list of { spec = {icon|icon_file|text}, callback = function() ... end }
	prev_callback = nil,
	next_callback = nil,
	close_preview_callback = nil,
	result_count = 1,
	anchor_top = false, -- true when the selection sits low on screen and the
	                    -- panel would otherwise cover it; anchors to the top instead.
	boxes = nil, -- selection boxes (screen-space, same shape showDict/onLookupWord
	                    -- receive) -- lets the card hug the selection itself, the
	                    -- same way FloatingActionMenu (the small menu) already does,
	                    -- instead of anchoring flush to the screen edge.
	popup_position_mode = nil, -- "near_word" (default, hug the selection -- see
	                    -- boxes above) or "screen_edge" (always anchor flush to
	                    -- the top/bottom screen edge instead, ignoring boxes);
	                    -- user-configurable, see FloatingDictionary
	                    -- :getPopupPositionMode. Only meaningful when
	                    -- center_on_screen is false.
	center_on_screen = false, -- true to center the card both horizontally and
	                    -- vertically instead of anchoring to top/bottom (used
	                    -- by the word-review popup); takes priority over
	                    -- anchor_top, since the two are mutually exclusive
	                    -- positioning modes.
	card_height_ratio = nil, -- fraction of screen height for the card's max
	                         -- height, as chosen by the user in the KOReader
	                         -- settings menu; falls back to PANEL_MAX_HEIGHT_RATIO.
	border_thickness = nil, -- popup border thickness in pixels, as chosen by
	                         -- the user in the settings menu; falls back to
	                         -- POPUP_BORDER_THICKNESS_DEFAULT.
	border_color = nil, -- popup border color (Blitbuffer color), derived from
	                     -- the user's configured border darkness; falls back
	                     -- to POPUP_BORDER_DARKNESS_DEFAULT's color.
	breadcrumb_labels = nil, -- ordered list of strings for the cascade trail; nil/short = hidden
	breadcrumb_callback = nil, -- function(index) called when a non-last breadcrumb word is tapped
	lookup_word_callback = nil, -- function(text) called when the user holds/selects a word in the definition body
	custom_title = nil, -- string; when set, replaces the breadcrumb strip with a
	                    -- plain left-aligned title (used by the word-review
	                    -- popup instead of the cascade breadcrumb/navigation).
	kindle_tabs = nil, -- Kindle style only: ordered list of
	                   -- { label = string, active = boolean, callback = function|nil }
	                   -- rendered as a full-width row of text tabs ("Dictionary
	                   -- / Wikipedia / Translate / Search", matching the
	                   -- reference screenshot) in place of the cascade
	                   -- breadcrumb strip. Built by showResult (see
	                   -- FloatingDictionary:showDict) only when the active
	                   -- style is Kindle; nil under every other style, or
	                   -- whenever a real cascade trail (2+ deep) needs to be
	                   -- shown instead, so back-navigation isn't lost.
	style_id = nil, -- popup presentation style id (POPUP_STYLE_CLASSIC/
	                -- POPUP_STYLE_KOBO/...), as chosen by the user in the
	                -- settings menu; falls back to POPUP_STYLE_DEFAULT. Only
	                -- ever affects layout constants and header CSS (see
	                -- getPopupStyleLayout/getPopupStyleHeaderCss) -- never
	                -- plugin logic or data.
})

function FloatingDictionaryPopup:init()
	-- ScrollHtmlWidget/HtmlBoxWidget (built below via makeHtmlWidget) keeps
	-- its own reference to `dialog` and uses it internally on every
	-- swipe-to-change-dictionary and scroll/pan-a-long-definition gesture
	-- (to trigger its own redraw/dirty handling). The real, normal-lookup
	-- popup always supplies a live widget here (dialog = dict_self.dialog);
	-- the word-review popup, which has no real dict_self/lookup context
	-- behind it, was being built with dialog = nil, and those exact two
	-- gestures crashing the whole reader traced back to that nil reference.
	-- Falling back to the popup itself -- it's the actual top-level widget
	-- that ends up shown via UIManager:show(), so it's just as live and
	-- valid a reference as dict_self.dialog is for the normal popup -- fixes
	-- this at the source, for every construction site, current and future.
	self.dialog = self.dialog or self

	-- Resolve this popup's presentation style once, up front: every layout
	-- constant below reads from this table instead of a fixed module-level
	-- constant, so switching styles never requires touching any of the
	-- logic that follows (dynamic height math, cascade breadcrumb, button
	-- row construction, ...). See the "Popup style" block near the top of
	-- this file for what each style actually configures.
	local layout = getPopupStyleLayout(self.style_id)
	self._layout = layout

	local screen_width = Screen:getWidth()
	local screen_height = Screen:getHeight()

	-- All cascade cards now share the exact same position and size (no
	-- per-depth inset/peek-behind effect); a new card fully replaces the
	-- previous one visually instead of nesting inside it.
	local side_margin = layout.card_outer_side_margin
	local edge_margin = layout.card_outer_bottom_margin

	-- Inset the card from the screen edges so the rounded corners read as a
	-- floating card rather than a full-bleed bar.
	self.width = screen_width - 2 * side_margin

	local height_ratio = self.card_height_ratio or PANEL_MAX_HEIGHT_RATIO
	local max_popup_height = math.floor(screen_height * height_ratio) - edge_margin

	if Device:isTouchDevice() then
		local range = Geom:new({ x = 0, y = 0, w = screen_width, h = screen_height })
		self.ges_events = {
			TapClose = { GestureRange:new({ ges = "tap", range = range }) },
			SwipeFollow = { GestureRange:new({ ges = "swipe", range = range }) },
			HoldStartText = { GestureRange:new({ ges = "hold", range = range }) },
			HoldPanText = { GestureRange:new({ ges = "hold_pan", range = range }) },
			HoldReleaseText = { GestureRange:new({ ges = "hold_release", range = range }) },
		}
	end

	if Device:hasKeys() then
		self.key_events = {
			Close = { { Device.input.group.Back } },
			Follow = { { "Press" } },
		}
	end

	local content_width = math.max(MIN_CONTENT_WIDTH, self.width - layout.content_padding_left - layout.content_padding_right)
	local buttons_full_width = math.max(1, self.width - 2 * (self.border_thickness or POPUP_BORDER_THICKNESS_DEFAULT))
	local buttons = self:makeButtons(buttons_full_width)
	local buttons_height = self:getWidgetHeight(buttons, self.button_row_height or BUTTON_HEIGHT)

	-- Breadcrumb strip: only built (and only takes up space) when there's an
	-- actual cascade trail (2+ steps) to show. Sits glued to the top of the
	-- card, above the word/definition area, with its own thin separator line.
	--
	-- custom_title (used by the word-review popup) reuses this exact same
	-- slot -- same height accounting, same separator line below it -- but
	-- renders a plain left-aligned label instead of the tappable cascade
	-- trail, and is never combined with an actual breadcrumb (a review card
	-- never has cascade history of its own).
	--
	-- Kindle's own tab row (self.kindle_tabs, see the field comment above)
	-- reuses this exact same slot too, and only when there's no real
	-- cascade trail to show instead -- a genuine 2+-deep breadcrumb (the
	-- user tapped a cross-reference link) still takes priority, so
	-- back-navigation through the chain is never lost under Kindle style.
	local breadcrumb = not self.custom_title and self:makeBreadcrumb(content_width) or nil
	local title_widget = self.custom_title and TextWidget:new({
		text = self.custom_title,
		face = Font:getFace("cfont", layout.breadcrumb_font_size),
		bold = true,
	}) or nil
	local kindle_tabs_widget
	if not self.custom_title and type(self.kindle_tabs) == "table" and #self.kindle_tabs > 0 then
		kindle_tabs_widget = self:makeKindleTabsRow(content_width)
	end
	local breadcrumb_rows = {}
	local breadcrumb_extra_height = 0
	local top_widgets = {}
	-- The cascade breadcrumb (or custom title) sits on top; Kindle's button
	-- row (Dictionary | buttons...) always stays, right under the breadcrumb
	-- when there is one, so navigating through links never drops the buttons.
	if breadcrumb or title_widget then
		table.insert(top_widgets, breadcrumb or title_widget)
	end
	if kindle_tabs_widget then
		table.insert(top_widgets, kindle_tabs_widget)
	end
	if #top_widgets > 0 then
		local top_height = 0
		local row_gap = Screen:scaleBySize(6)
		for top_index, top_widget in ipairs(top_widgets) do
			local widget_height = self:getWidgetHeight(top_widget, Screen:scaleBySize(layout.breadcrumb_font_size + 6))
			-- Pad each row out to the exact same total width as the other rows
			-- in the card (html body, separator, buttons) with a trailing
			-- filler span, so it stays flush left instead of being re-centered.
			local top_widget_width = (top_widget:getSize() and top_widget:getSize().w) or 0
			local top_filler = math.max(0, content_width - top_widget_width)
			if top_index > 1 then
				table.insert(breadcrumb_rows, VerticalSpan:new({ width = row_gap }))
				top_height = top_height + row_gap
			end
			table.insert(breadcrumb_rows, HorizontalGroup:new({
				HorizontalSpan:new({ width = layout.content_padding_left }),
				top_widget,
				HorizontalSpan:new({ width = top_filler }),
				HorizontalSpan:new({ width = layout.content_padding_right }),
			}))
			top_height = top_height + widget_height
		end
		table.insert(breadcrumb_rows, VerticalSpan:new({ width = layout.breadcrumb_gap }))
		table.insert(breadcrumb_rows, LineWidget:new({
			background = layout.breadcrumb_separator_color,
			dimen = Geom:new({ w = layout.top_border_only and self.width or (self.width - 2 * (self.border_thickness or POPUP_BORDER_THICKNESS_DEFAULT)), h = layout.button_row_separator_width }),
		}))
		table.insert(breadcrumb_rows, VerticalSpan:new({ width = layout.breadcrumb_bottom_margin }))
		breadcrumb_extra_height = top_height + layout.breadcrumb_gap + layout.button_row_separator_width + layout.breadcrumb_bottom_margin
	end

	local border_thickness = self.border_thickness or POPUP_BORDER_THICKNESS_DEFAULT
	local border_color = self.border_color or Blitbuffer.Color8(math.floor((1 - POPUP_BORDER_DARKNESS_DEFAULT) * 255 + 0.5))
	-- top_border_only (Kindle): only the top edge gets a border-thickness
	-- worth of extra height (a single rule); Classic/Kobo reserve
	-- border_thickness on both the top and bottom edge, since their
	-- FrameContainer draws a real border on all four sides.
	local border_height_allowance = layout.top_border_only and border_thickness or (2 * border_thickness)
	-- Kindle with the card docked at the TOP of the screen: its top rule
	-- would sit at the screen edge and is useless, so that same black rule
	-- (same color/thickness/renderer as the one shown when the card is at
	-- the bottom) is used as the separator under the dictionary name instead
	-- of the gray hairline. The card never shows both at once.
	local kindle_top_docked = (layout.top_border_only and self.anchor_top) and true or false
	local body_sep_h = layout.button_row_separator_width
	local body_sep_color = layout.body_separator_color
	local kindle_end_line_h = 0
	if layout.top_border_only then
		-- Kindle: the gray hairline above the footer is not drawn at all
		-- (it showed up as an unwanted gray line at the screen's bottom).
		body_sep_h = 0
	end
	if kindle_top_docked then
		-- Card at the top: one clean black line as the very last row of the
		-- card, so nothing white sits below it -- just the book page.
		border_height_allowance = 0
		kindle_end_line_h = math.max(1, border_thickness)
	end

	local fixed_height = layout.panel_padding_top + breadcrumb_extra_height + layout.text_button_gap
		+ body_sep_h + layout.button_row_separator_gap + buttons_height
		+ layout.panel_padding_bottom + border_height_allowance + kindle_end_line_h
	local min_html_height = Screen:scaleBySize(40)
	local max_html_height = math.max(max_popup_height - fixed_height, min_html_height)

	-- Dynamic height: `max_html_height` (derived from the user's configured
	-- max-height setting, card_height_ratio) is now a ceiling, not a fixed
	-- size. We first build the html widget at that ceiling -- this is also
	-- the final widget used whenever we can't safely tell how tall the
	-- content actually is -- and then, when possible, measure the content's
	-- own natural height and shrink down to it so short
	-- definitions/translations/synonyms/error messages ("No hay
	-- coincidencias", etc.) don't leave a big empty gap under the text.
	-- Content taller than the ceiling is left exactly as before: clamped to
	-- max_html_height with the html widget's own scrolling (swipe/tap or the
	-- scroll bar), unchanged.
	self.htmlwidget = self:makeHtmlWidget(content_width, max_html_height, self.html_body)
	local html_height = max_html_height

	local natural_height = self:getHtmlContentHeight(self.htmlwidget)
		or self:estimateHtmlContentHeight(content_width, self.html_body)
	if natural_height and natural_height < max_html_height then
		html_height = math.max(min_html_height, math.ceil(natural_height) + Screen:scaleBySize(4))
		html_height = math.min(html_height, max_html_height)
		if html_height < max_html_height then
			-- Rebuild at the tighter height so the frame and the
			-- scrollable viewport actually match the shorter content,
			-- instead of just visually cropping a taller widget.
			self.htmlwidget = self:makeHtmlWidget(content_width, html_height, self.html_body)
		end
	end

	self.height = fixed_height + html_height

	local body_rows = {}
	-- top_border_only (Kindle style): a single rule along the very top
	-- edge instead of a border on all four sides -- see the layout comment
	-- above. The FrameContainer itself gets bordersize 0 below, so this is
	-- the *only* border drawn.
	local frame_bordersize = border_thickness
	if layout.top_border_only then
		frame_bordersize = 0
	end
	if layout.top_border_only and not kindle_top_docked then
		table.insert(body_rows, LineWidget:new({
			background = border_color,
			dimen = Geom:new({ w = self.width, h = math.max(1, border_thickness) }),
		}))
	end
	table.insert(body_rows, VerticalSpan:new({ width = layout.panel_padding_top }))
	for _, row in ipairs(breadcrumb_rows) do
		table.insert(body_rows, row)
	end
	table.insert(body_rows, HorizontalGroup:new({
		HorizontalSpan:new({ width = layout.content_padding_left }),
		self.htmlwidget,
		HorizontalSpan:new({ width = layout.content_padding_right }),
	}))
	table.insert(body_rows, VerticalSpan:new({ width = layout.text_button_gap }))
	if body_sep_h > 0 then
		table.insert(body_rows, LineWidget:new({
			background = body_sep_color,
			dimen = Geom:new({ w = layout.top_border_only and self.width or (self.width - 2 * border_thickness), h = body_sep_h }),
		}))
	end
	table.insert(body_rows, VerticalSpan:new({ width = layout.button_row_separator_gap }))
	table.insert(body_rows, buttons)
	table.insert(body_rows, VerticalSpan:new({ width = layout.panel_padding_bottom }))
	if kindle_end_line_h > 0 then
		table.insert(body_rows, LineWidget:new({
			background = border_color,
			dimen = Geom:new({ w = self.width, h = kindle_end_line_h }),
		}))
	end

	self.container = FrameContainer:new({
		background = Blitbuffer.COLOR_WHITE,
		bordersize = frame_bordersize,
		color = border_color,
		radius = layout.card_radius,
		margin = 0,
		padding = 0,
		VerticalGroup:new(body_rows),
	})

	local card_row = HorizontalGroup:new({
		HorizontalSpan:new({ width = side_margin }),
		self.container,
		HorizontalSpan:new({ width = side_margin }),
	})

	if self.center_on_screen then
		-- Word-review popup: centered exactly in the middle of the screen,
		-- both horizontally and vertically, instead of anchored to an edge.
		self[1] = CenterContainer:new({
			dimen = Screen:getSize(),
			card_row,
		})
	else
		-- Hug the card as close as possible to the actual selection, the
		-- same way the small "Highlight / Add Note" menu (FloatingActionMenu)
		-- already does: just above or just below the selection's own
		-- bounding box, rather than flush against the top/bottom screen
		-- edge. anchor_top (from shouldAnchorTop) still decides which side
		-- is preferred; if that preferred side doesn't actually have room,
		-- fall back to whichever side does, and only fall back to the plain
		-- edge-anchored position when no selection boxes are available at
		-- all (shouldn't normally happen), OR when the user has explicitly
		-- chosen "screen_edge" positioning mode (see
		-- FloatingDictionary:getPopupPositionMode) -- in which case this
		-- skips straight to that same edge-anchored fallback on purpose,
		-- ignoring self.boxes entirely, for a fixed/predictable spot.
		local gap = Screen:scaleBySize(8)
		local sel_top, sel_bottom
		if self.popup_position_mode ~= POPUP_POSITION_SCREEN_EDGE then
			for _, box in ipairs(self.boxes or {}) do
				if type(box) == "table" and box.y and box.h then
					local y0, y1 = box.y, box.y + box.h
					sel_top = sel_top and math.min(sel_top, y0) or y0
					sel_bottom = sel_bottom and math.max(sel_bottom, y1) or y1
				end
			end
		end

		local target_y
		if sel_top and sel_bottom then
			local top_candidate = sel_top - gap - self.height
			local bottom_candidate = sel_bottom + gap
			local fits_top = top_candidate >= edge_margin
			local fits_bottom = (bottom_candidate + self.height) <= (screen_height - edge_margin)

			if self.anchor_top and fits_top then
				target_y = top_candidate
			elseif not self.anchor_top and fits_bottom then
				target_y = bottom_candidate
			elseif fits_top then
				target_y = top_candidate
			elseif fits_bottom then
				target_y = bottom_candidate
			else
				-- Neither side has room without running off screen: clamp
				-- fully on screen, closest to the preferred side, rather
				-- than letting the card fall off the edge.
				target_y = self.anchor_top and top_candidate or bottom_candidate
				target_y = math.max(edge_margin, math.min(target_y, screen_height - self.height - edge_margin))
			end
		else
			-- No usable selection boxes: fall back to the old plain
			-- edge-anchored behavior.
			target_y = self.anchor_top and edge_margin or (screen_height - self.height - edge_margin)
		end

		self[1] = VerticalGroup:new({
			VerticalSpan:new({ width = math.max(0, math.floor(target_y)) }),
			card_row,
		})
	end
end

-- Builds the cascade breadcrumb strip (e.g. "... -> Patas -> Pelo -> ADN ->
-- Vivo -> Hidrocarburo"), or returns nil when there's nothing to show (fewer
-- than 2 steps in the trail). Words are built from the *end* backwards so the
-- most recent lookup (always kept, always bold) is guaranteed to fit; older
-- words are added while there's still room, and a leading "..." replaces
-- whatever didn't fit. The whole thing never exceeds `width`.
function FloatingDictionaryPopup:makeBreadcrumb(width)
	local labels = self.breadcrumb_labels
	if type(labels) ~= "table" or #labels <= 1 then
		return nil
	end

	local layout = self._layout or getPopupStyleLayout(self.style_id)
	local face = Font:getFace("cfont", layout.breadcrumb_font_size)
	local count = #labels

	local function measure(text, bold)
		local probe = TextWidget:new({ text = text, face = face, bold = bold })
		local w = probe:getSize().w
		probe:free()
		return w
	end

	local arrow_w = measure(BREADCRUMB_ARROW_TEXT, false)
	local ellipsis_w = measure(BREADCRUMB_ELLIPSIS_TEXT, false)

	-- Walk backwards from the last (current, bold) word, greedily including
	-- older steps while they still fit alongside their arrow.
	local included_from = count + 1 -- lowest index included so far (exclusive bound)
	local used_width = 0

	for i = count, 1, -1 do
		local is_last = (i == count)
		local word_w = measure(labels[i], is_last)
		local arrow_cost = is_last and 0 or arrow_w
		local candidate_width = used_width + word_w + arrow_cost

		-- Reserve room for a leading "... -> " unless this is already word 1
		-- (in which case there's nothing left to truncate, so no ellipsis
		-- needed and the full trail is used as-is).
		local reserve = (i > 1) and (ellipsis_w + arrow_w) or 0

		if i < count and candidate_width + reserve > width then
			break
		end

		used_width = candidate_width
		included_from = i
	end

	-- Degenerate case: even the single last word doesn't fit the width on its
	-- own. Show just the word (unbounded), rather than nothing at all.
	if included_from > count then
		included_from = count
	end

	local widgets = {}
	local truncated = included_from > 1

	if truncated then
		table.insert(widgets, TextWidget:new({ text = BREADCRUMB_ELLIPSIS_TEXT, face = face }))
		table.insert(widgets, TextWidget:new({ text = BREADCRUMB_ARROW_TEXT, face = face }))
	end

	for i = included_from, count do
		local is_last = (i == count)
		if is_last then
			table.insert(widgets, TextWidget:new({ text = labels[i], face = face, bold = true }))
		else
			table.insert(widgets, BreadcrumbWord:new({
				text = labels[i],
				face = face,
				bold = false,
				callback = self.breadcrumb_callback and function()
					self.breadcrumb_callback(i)
				end,
			}))
			table.insert(widgets, TextWidget:new({ text = BREADCRUMB_ARROW_TEXT, face = face }))
		end
	end

	return HorizontalGroup:new(widgets)
end

-- Kindle style only: renders self.kindle_tabs (see the field comment above)
-- as a left-packed row of plain text tabs, one after another (never
-- stretched to fill the row like the footer's "justify" buttons), matching
-- the reference screenshot's "Dictionary  Wikipedia  Translate  Search"
-- line. "Dictionary" is always first; every other entry is a button the
-- user configured (text buttons AND buttons from other plugins), in exactly
-- the order the user set. Reuses BreadcrumbWord (a bare tappable label, no
-- border/background/padding of its own) instead of PreviewButton
-- specifically so the first tab's text lines up exactly flush with the
-- definition body's own left margin. The active tab (always "Dictionary")
-- is bold/black, carries a relatively thick bar underneath it, and is not
-- tappable; the others are plain-weight, gray, sit flush with the active
-- tab's baseline, and each tap directly runs that action.
--
-- Labels are NEVER truncated: every tab is exactly as wide as its own full
-- text (there is no max_width / ellipsis anywhere in this row). If the whole
-- row would be wider than the popup, the gap between tabs shrinks first and,
-- only if that still isn't enough, the font size is reduced a step at a time
-- until every full label fits on the one row.
function FloatingDictionaryPopup:makeKindleTabsRow(width)
	local tabs = self.kindle_tabs
	if type(tabs) ~= "table" or #tabs == 0 then
		return HorizontalGroup:new({})
	end

	local layout = self._layout or getPopupStyleLayout(self.style_id)
	local base_font_size = layout.breadcrumb_font_size + 2
	local min_font_size = math.max(8, base_font_size - 8)
	local base_gap = Screen:scaleBySize(20)
	local min_gap = Screen:scaleBySize(8)
	local bar_thickness = Screen:scaleBySize(3)
	local bar_gap = Screen:scaleBySize(3)
	local gap_count = #tabs - 1

	-- Total width of all the (full, untruncated) labels at a given font size.
	local function measureLabels(font_size)
		local face = Font:getFace("cfont", font_size)
		local total = 0
		for _, tab in ipairs(tabs) do
			local probe = TextWidget:new({
				text = tab.label or "",
				face = face,
				bold = tab.active and true or false,
			})
			local size = probe:getSize()
			total = total + (size and size.w or 0)
			probe:free()
		end
		return face, total
	end

	local function computeGap(labels_total)
		if gap_count <= 0 then
			return 0
		end
		local free = math.floor((width - labels_total) / gap_count)
		return math.max(min_gap, math.min(base_gap, free))
	end

	local font_size = base_font_size
	local face, labels_total = measureLabels(font_size)
	local gap = computeGap(labels_total)
	while font_size > min_font_size and labels_total + gap * gap_count > width do
		font_size = font_size - 1
		face, labels_total = measureLabels(font_size)
		gap = computeGap(labels_total)
	end

	local widgets = {}
	for index, tab in ipairs(tabs) do
		if index > 1 then
			table.insert(widgets, HorizontalSpan:new({ width = gap }))
		end

		local label = BreadcrumbWord:new({
			text = tab.label,
			face = face,
			bold = tab.active and true or false,
			-- Explicit pure black for the active tab (rather than leaving
			-- fgcolor nil) so it never reads as a lighter default/gray on
			-- devices where "unset" isn't quite black.
			fgcolor = tab.active and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_GRAY,
			callback = tab.callback,
		})
		local label_width = label:getSize() and label:getSize().w or 0

		-- Underline indicator: a solid bar under the active tab only, the
		-- same width as its label. Inactive tabs get an invisible spacer of
		-- identical height so every tab's label still lines up on the same
		-- baseline regardless of which one is active.
		local indicator
		if tab.active then
			indicator = LineWidget:new({
				background = Blitbuffer.COLOR_BLACK,
				dimen = Geom:new({ w = label_width, h = bar_thickness }),
			})
		else
			indicator = VerticalSpan:new({ width = bar_thickness })
		end

		table.insert(widgets, VerticalGroup:new({
			align = "left",
			label,
			VerticalSpan:new({ width = bar_gap }),
			indicator,
		}))
	end

	return HorizontalGroup:new(widgets)
end

-- Builds the footer row of buttons.
--
-- IMPORTANT (issue: custom Button Text getting truncated like "Traduc..."):
-- in the "justify" layout mode (Classic/Kindle) each button now measures
-- the natural width its own label needs -- using the exact same face/bold
-- settings the button will render with -- and only then distributes any
-- leftover horizontal space evenly between the buttons. When the sum of
-- the natural widths already exceeds the available row width, the buttons
-- are shrunk proportionally but never below their own measured minimum, so
-- a fully visible (non-truncated) label is the preferred outcome in every
-- case. TextWidget's own max_width/ellipsis path is only ever hit as a last
-- resort when the sum genuinely cannot fit even at minimum size.
function FloatingDictionaryPopup:makeButtons(width)
	local layout = self._layout or getPopupStyleLayout(self.style_id)
	local button_height = self.button_row_height or BUTTON_HEIGHT
	local icon_size = self.button_icon_size or KOREADER_ICON_SIZE
	local separator_width = layout.button_row_separator_width
	local separator_color = layout.body_separator_color
	local button_specs = {}

	-- Dictionary-navigation (prev/next) and external-plugin buttons now
	-- arrive as ordinary entries inside self.actions, in whatever order and
	-- visibility the user picked from the KOReader settings menu, so they
	-- aren't hardcoded here anymore. The settings gear button has been
	-- removed from this popup; all configuration is managed exclusively
	-- from the KOReader menu.
	for index, action in ipairs(self.actions or {}) do
		table.insert(button_specs, {
			spec = action.spec or { icon = ICON_SEARCH },
			callback = function()
				return self:onActionButton(index)
			end,
		})
	end

	local button_count = #button_specs
	if button_count == 0 then
		-- No footer actions to show at all: render an empty, zero-height
		-- row instead of dividing by zero below.
		return HorizontalGroup:new({})
	end

	-- Kobo's reference footer: small, natural-width icon buttons packed
	-- together and pinned to the left, with the rest of the row left empty
	-- -- never stretched/justified to fill the full width like Classic.
	if layout.button_layout_mode == "compact_left" then
		local compact_height = math.floor(button_height * (layout.button_height_scale or 1))
		local compact_icon_size = math.floor(icon_size * (layout.button_icon_scale or 1))
		local gap = layout.button_compact_gap or 0

		local function makeCompactButton(spec, callback)
			spec = spec or {}
			return PreviewButton:new({
				text = spec.text,
				icon = spec.icon,
				icon_file = spec.icon_file,
				face = self.button_face,
				disabled = spec.disabled,
				width = nil,
				auto_width = true, -- natural width, not stretched to fill a slot
				no_truncate = true,
				height = compact_height,
				icon_width = compact_icon_size,
				icon_height = compact_icon_size,
				show_parent = self,
				callback = callback,
			})
		end

		local widgets = {}
		for index, item in ipairs(button_specs) do
			if index > 1 and gap > 0 then
				table.insert(widgets, HorizontalSpan:new({ width = gap }))
			end
			table.insert(widgets, makeCompactButton(item.spec, item.callback))
		end

		-- Left-align the packed group within the full row width, but start
		-- it at the same left margin as the rest of the popup's content
		-- (content_padding_left) instead of flush against the card's inner
		-- edge -- otherwise the icon column reads as detached/misaligned
		-- from the headword, dictionary name and definition above it. The
		-- group itself stays at its natural (smaller) size, with an
		-- invisible spacer absorbing whatever width is left over on the
		-- right, so buttons never get stretched or redistributed across
		-- the row.
		local left_margin = layout.content_padding_left or 0
		local group = HorizontalGroup:new(widgets)
		local group_width = group:getSize().w or 0
		local leftover = math.max(0, width - left_margin - group_width)
		return HorizontalGroup:new({
			HorizontalSpan:new({ width = left_margin }),
			group,
			HorizontalSpan:new({ width = leftover }),
		})
	end

	-- "justify" layout mode (Classic/Kindle): the row fills the full width.
	-- Each button's *minimum* width is measured from its own label / icon
	-- first so a long custom Button Text ("Traducir palabra", ...) still
	-- gets a slot wide enough to render it whole whenever the row can
	-- afford it, and never gets ellipsised while there's still slack to
	-- distribute. Only when the row genuinely can't fit everything at
	-- minimum size do we compress; in that (rare) case TextWidget still
	-- truncates as a last resort.
	local separator_count = math.max(0, button_count - 1)
	local available_button_width = math.max(1, width - separator_width * separator_count)

	local text_probe_face = self.button_face or Font:getFace("cfont", UI_FONT_SIZE)
	local min_widths = {}
	local total_min = 0
	for index, item in ipairs(button_specs) do
		local spec = item.spec or {}
		local min_w
		if spec.icon_file or spec.icon then
			min_w = icon_size + 2 * Size.padding.button
		else
			local probe = TextWidget:new({
				text = spec.text or "",
				face = text_probe_face,
				bold = true,
			})
			local sz = probe:getSize()
			probe:free()
			min_w = (sz and sz.w or 0) + 2 * Size.padding.button + Screen:scaleBySize(4)
		end
		min_widths[index] = min_w
		total_min = total_min + min_w
	end

	local use_min_widths = total_min <= available_button_width
	local per_button_extra, extra_remainder, fallback_button_width, fallback_remainder
	if use_min_widths then
		local extra = available_button_width - total_min
		per_button_extra = math.floor(extra / button_count)
		extra_remainder = extra - per_button_extra * button_count
	else
		-- Ni siquiera cabe el texto mínimo: reparto proporcional al ancho
		-- disponible, nunca por debajo del mínimo calculado para cada
		-- botón (así el texto personalizado nunca queda cortado "de
		-- gratis", y en el peor caso el widget aún tiene margen para
		-- mostrar el texto completo).
		fallback_button_width = math.floor(available_button_width / button_count)
		fallback_remainder = available_button_width - (fallback_button_width * button_count)
	end

	local function getButtonWidth(index)
		if use_min_widths then
			local w = min_widths[index] + per_button_extra
			if index <= extra_remainder then
				w = w + 1
			end
			return w
		end
		local w = fallback_button_width + (index <= fallback_remainder and 1 or 0)
		return math.max(w, min_widths[index] or 0)
	end

	local function makeButton(spec, callback, index)
		spec = spec or {}
		return PreviewButton:new({
			text = spec.text,
			icon = spec.icon,
			icon_file = spec.icon_file,
			face = self.button_face,
			disabled = spec.disabled,
			width = getButtonWidth(index),
			no_truncate = true,
			height = button_height,
			icon_width = icon_size,
			icon_height = icon_size,
			show_parent = self,
			callback = callback,
		})
	end

	local function makeSeparator()
		return LineWidget:new({
			background = separator_color,
			dimen = Geom:new({
				w = separator_width,
				h = button_height,
			}),
		})
	end

	local widgets = {}
	for index, item in ipairs(button_specs) do
		if index > 1 then
			table.insert(widgets, makeSeparator())
		end
		table.insert(widgets, makeButton(item.spec, item.callback, index))
	end

	return HorizontalGroup:new(widgets)
end

function FloatingDictionaryPopup:getWidgetHeight(widget, fallback)
	local ok, size = pcall(function()
		return widget:getSize()
	end)

	if ok and size and size.h then
		return size.h
	end

	return fallback
end

-- Attempts to read the natural (unclamped) rendered height of an already
-- constructed ScrollHtmlWidget -- i.e. how tall its html content actually is,
-- regardless of the `height` it was given to fit inside. This is what lets
-- the popup shrink to short content (a brief definition, "No hay
-- coincidencias", a one-line error, ...) instead of always reserving the
-- user-configured maximum height.
--
-- KOReader's ScrollHtmlWidget/HtmlBoxWidget (frontend/ui/widget/htmlboxwidget.lua)
-- exposes exactly one public API for this: `getSinglePageHeight()`. It lays
-- out the html at the widget's current width/height, and returns the actual
-- used (ink) height of the content *only* when everything fits on a single
-- MuPDF "page" inside the box we gave it (i.e. page_count == 1); it returns
-- nil when the content needs more than one page, meaning it's taller than
-- the box we built it with and would need to scroll. That nil case is
-- exactly the signal we want too: "don't shrink, this content needs the
-- full ceiling (or more, via scrolling)".
--
-- Every access is still pcall-guarded and falls back to returning nil
-- (meaning "unknown, use the estimator or the ceiling instead") on any
-- error, so a KOReader version where this internal differs simply keeps the
-- previous fixed-max-height behaviour instead of breaking.
function FloatingDictionaryPopup:getHtmlContentHeight(widget)
	if not widget or not widget.getSinglePageHeight then
		return nil
	end

	local ok, h = pcall(function()
		return widget:getSinglePageHeight()
	end)

	if ok and type(h) == "number" and h > 0 then
		return h
	end

	return nil
end

-- Rough but entirely self-contained estimate of how tall `html_body` will
-- render at `content_width` with this plugin's own font size, expressed in
-- the same scaled-pixel units as `self.height`.
--
-- Unlike `getHtmlContentHeight` above, this never depends on any
-- KOReader-internal widget field (those vary across versions/devices, and
-- when absent silently leave the popup always at the full max height). It
-- only strips the html down to plain text and does simple line-wrapping
-- arithmetic using metrics that mirror the CSS this plugin itself renders
-- with (body { line-height: 1.3 }, no extra body/paragraph padding or
-- margin -- see getBaseCss()). It deliberately errs toward a slightly
-- *taller* estimate rather than a shorter one: an estimate that's a bit too
-- tall just leaves a little unused space, while one that's too short would
-- clip the last line of text.
function FloatingDictionaryPopup:estimateHtmlContentHeight(content_width, html_body)
	if not html_body or html_body == "" or not content_width or content_width <= 0 then
		return nil
	end

	local text = html_body

	-- Block-level tags force a line break; turn each into "\n" *before*
	-- stripping tags, so paragraph/list-item/heading boundaries aren't lost.
	text = text:gsub("<%s*br%s*/?%s*>", "\n")
	text = text:gsub("<%s*/?%s*p[^>]*>", "\n")
	text = text:gsub("<%s*/?%s*div[^>]*>", "\n")
	text = text:gsub("<%s*/?%s*li[^>]*>", "\n")
	text = text:gsub("<%s*/?%s*h[1-6][^>]*>", "\n")
	-- Strip every remaining tag (inline formatting, spans, links, etc.).
	text = text:gsub("<[^>]+>", "")
	-- Decode the handful of entities that actually show up in this plugin's
	-- own generated markup.
	text = text:gsub("&nbsp;", " ")
	text = text:gsub("&amp;", "&")
	text = text:gsub("&lt;", "<")
	text = text:gsub("&gt;", ">")
	text = text:gsub("&quot;", '"')
	text = text:gsub("&#39;", "'")
	-- Trim leading/trailing blank lines so a single paragraph/list item at
	-- the very start or end of the markup doesn't add a spurious extra
	-- blank line to the count.
	text = text:gsub("^%s*\n+", "")
	text = text:gsub("\n+%s*$", "")

	local font_size = self.doc_font_size or Screen:scaleBySize(18)
	-- Average glyph advance width for a proportional latin font, as a
	-- fraction of the font size. Deliberately generous (assumes slightly
	-- *wider* characters than typical) so the estimated line count -- and
	-- therefore height -- errs tall rather than short.
	local avg_char_width = font_size * 0.62
	local chars_per_line = math.max(1, math.floor(content_width / avg_char_width))
	local line_height = font_size * 1.3 -- matches this plugin's own body { line-height: 1.3 }

	local total_lines = 0
	local saw_content = false
	local prev_blank = false
	for line in (text .. "\n"):gmatch("([^\n]*)\n") do
		local trimmed = line:gsub("^%s+", ""):gsub("%s+$", "")
		if trimmed == "" then
			-- Collapse runs of consecutive blank lines down to a single
			-- blank line's worth of height (normal whitespace-collapsing
			-- behaviour), and ignore leading blank lines entirely.
			if saw_content and not prev_blank then
				total_lines = total_lines + 1
				prev_blank = true
			end
		else
			local wrapped = math.max(1, math.ceil(#trimmed / chars_per_line))
			total_lines = total_lines + wrapped
			saw_content = true
			prev_blank = false
		end
	end

	if not saw_content or total_lines <= 0 then
		return nil
	end

	-- Small safety buffer for rounding/descenders/inline images.
	return math.ceil(total_lines * line_height) + Screen:scaleBySize(6)
end

function FloatingDictionaryPopup:makeHtmlWidget(content_width, height, html_body)
	return ScrollHtmlWidget:new({
		html_body = html_body or self.html_body,
		is_xhtml = true,
		css = self.css or FALLBACK_CSS,
		html_resource_directory = self.html_resource_directory,
		default_font_size = self.doc_font_size,
		width = content_width,
		height = height,
		scroll_bar_width = Screen:scaleBySize(6),
		text_scroll_span = Screen:scaleBySize(8),
		dialog = self.dialog,
		highlight_text_selection = true,
	})
end

function FloatingDictionaryPopup:onShow()
	UIManager:setDirty(self.dialog, function()
		return "ui", self.container.dimen
	end)
end

function FloatingDictionaryPopup:onCloseWidget()
	UIManager:setDirty(self.dialog, function()
		return "partial", self.container.dimen
	end)
end

function FloatingDictionaryPopup:onClose()
	if self.close_preview_callback then
		return self.close_preview_callback()
	end
	UIManager:close(self)
	return true
end

function FloatingDictionaryPopup:onClosePreview()
	return self:onClose()
end

function FloatingDictionaryPopup:onActionButton(action_index)
	local entry = self.actions and self.actions[action_index]
	if not entry then
		return true
	end

	if entry.needs_network then
		-- Wikipedia/Translate: don't close this card yet -- wait for
		-- NetworkMgr:runWhenOnline to confirm we're actually online (it
		-- shows the "connect to wifi?" prompt itself when needed). If the
		-- user declines, this callback is simply never invoked and the card
		-- is left open exactly as it was, instead of closing while leaving
		-- the selected word with no dictionary popup to show for it.
		local NetworkMgr = require("ui/network/manager")
		NetworkMgr:runWhenOnline(function()
			UIManager:close(self)
			if entry.callback then
				entry.callback()
			end
		end)
		return true
	end

	UIManager:close(self)
	if entry.callback then
		return entry.callback()
	end
	return true
end


function FloatingDictionaryPopup:onPrevDictionary()
	if not self.result_count or self.result_count <= 1 then
		return true
	end

	UIManager:close(self)
	if self.prev_callback then
		return self.prev_callback()
	end
	return true
end

function FloatingDictionaryPopup:onNextDictionary()
	if not self.result_count or self.result_count <= 1 then
		return true
	end

	UIManager:close(self)
	if self.next_callback then
		return self.next_callback()
	end
	return true
end

function FloatingDictionaryPopup:onShowButtonSettings()
	UIManager:close(self)
	if self.open_button_settings_callback then
		return self.open_button_settings_callback()
	end
	return true
end

function FloatingDictionaryPopup:onTapClose(_arg, ges)
	if
		ges
		and ges.pos
		and self.container
		and self.container.dimen
		and ges.pos:notIntersectWith(self.container.dimen)
	then
		return self:onClosePreview()
	end

	return false
end

function FloatingDictionaryPopup:onHoldStartText(_arg, ges)
	if self.container and self.container.dimen and ges and ges.pos
		and ges.pos:notIntersectWith(self.container.dimen) then
		-- Hold started outside the card itself (e.g. on the book text behind
		-- it): let it fall through to the reader instead of being swallowed
		-- here, so the user can select a brand new word in the book while
		-- this popup is open. showPreview/renderCascadeFrame already treat
		-- any such fresh (non-cascade) lookup as the start of a new trail,
		-- closing this whole cascade and starting the breadcrumb over.
		return false
	end

	local box = self.htmlwidget and self.htmlwidget.htmlbox_widget
	if not box or not box.onHoldStartText then
		return false
	end
	return box:onHoldStartText(_arg, ges)
end

function FloatingDictionaryPopup:onHoldPanText(_arg, ges)
	if self.container and self.container.dimen and ges and ges.pos
		and ges.pos:notIntersectWith(self.container.dimen) then
		return false
	end

	local box = self.htmlwidget and self.htmlwidget.htmlbox_widget
	if not box or not box.onHoldPanText then
		return false
	end
	return box:onHoldPanText(_arg, ges)
end

function FloatingDictionaryPopup:onHoldReleaseText(_arg, ges)
	if self.container and self.container.dimen and ges and ges.pos
		and ges.pos:notIntersectWith(self.container.dimen) then
		return false
	end

	local box = self.htmlwidget and self.htmlwidget.htmlbox_widget
	if not box or not box.onHoldReleaseText then
		return false
	end

	local selected_text
	local ok = box:onHoldReleaseText(function(text)
		selected_text = text
	end, ges)

	if selected_text and selected_text ~= "" and self.lookup_word_callback then
		self.lookup_word_callback(selected_text)
	end

	return ok
end

function FloatingDictionaryPopup:onSwipeFollow(_arg, ges)
	if not ges or not ges.direction then
		return false
	end

	if ges.direction == "west" then
		return self:onNextDictionary()
	elseif ges.direction == "east" then
		return self:onPrevDictionary()
	elseif self.center_on_screen and (ges.direction == "north" or ges.direction == "south") then
		-- Centered card: either vertical swipe direction dismisses it, since
		-- there's no bottom/top edge it's anchored to.
		return self:onClosePreview()
	elseif ges.direction == (self.anchor_top and "north" or "south") then
		-- Swipe away from wherever the card is currently anchored: down to
		-- dismiss a bottom card, up to dismiss a top card.
		return self:onClosePreview()
	end

	return false
end

-- Button-settings popup ------------------------------------------------------
-- A small centered card, built the same way as FloatingDictionaryPopup (white
-- FrameContainer, whole-screen tap-outside-to-close, Back key to close), but
-- listing one row per footer button. Each row is itself a HorizontalGroup of
-- independently tappable chips (reusing PreviewButton): a wide label chip
-- that toggles visibility, plus a ↑ and/or ↓ chip that reorders the button.
-- Only the arrow(s) that would actually do something are shown, so the first
-- button in the list only gets ↓, the last one only ↑, and everything
-- in between gets both.

local FloatingDictionaryButtonSettingsPopup = InputContainer:extend({
	body = nil, -- prebuilt VerticalGroup of rows (title, dividers, action rows, external toggle)
	close_callback = nil,
	on_swipe = nil, -- optional callback(ges), only fired for swipes landing on the card
	border_thickness = nil, -- popup border thickness in pixels, as chosen by
	                         -- the user in the settings menu; falls back to
	                         -- POPUP_BORDER_THICKNESS_DEFAULT.
	border_color = nil, -- popup border color (Blitbuffer color), derived from
	                     -- the user's configured border darkness; falls back
	                     -- to POPUP_BORDER_DARKNESS_DEFAULT's color.
})

function FloatingDictionaryButtonSettingsPopup:init()
	local screen_width = Screen:getWidth()
	local screen_height = Screen:getHeight()

	if Device:isTouchDevice() then
		local range = Geom:new({ x = 0, y = 0, w = screen_width, h = screen_height })
		self.ges_events = {
			TapClose = { GestureRange:new({ ges = "tap", range = range }) },
			-- Same west/east paging gesture FloatingDictionaryPopup uses to
			-- flip between dictionary results, reused here so a long Font
			-- tab list can be paged with a swipe instead of only the arrows.
			SwipePage = { GestureRange:new({ ges = "swipe", range = range }) },
		}
	end

	if Device:hasKeys() then
		self.key_events = {
			Close = { { Device.input.group.Back } },
		}
	end

	local border_thickness = self.border_thickness or POPUP_BORDER_THICKNESS_DEFAULT
	local border_color = self.border_color or Blitbuffer.Color8(math.floor((1 - POPUP_BORDER_DARKNESS_DEFAULT) * 255 + 0.5))

	self.card = FrameContainer:new({
		background = Blitbuffer.COLOR_WHITE,
		bordersize = border_thickness,
		color = border_color,
		radius = CARD_RADIUS,
		padding = Screen:scaleBySize(10),
		self.body,
	})

	self[1] = CenterContainer:new({
		dimen = Geom:new({ w = screen_width, h = screen_height }),
		self.card,
	})
end

function FloatingDictionaryButtonSettingsPopup:onShow()
	UIManager:setDirty(self, function()
		return "ui", self.card.dimen
	end)
end

function FloatingDictionaryButtonSettingsPopup:onCloseWidget()
	UIManager:setDirty(self, function()
		return "partial", self.card.dimen
	end)
end

function FloatingDictionaryButtonSettingsPopup:onClose()
	UIManager:close(self)
	if self.close_callback then
		return self.close_callback()
	end
	return true
end

function FloatingDictionaryButtonSettingsPopup:onTapClose(_arg, ges)
	if ges and ges.pos and self.card and self.card.dimen and ges.pos:notIntersectWith(self.card.dimen) then
		return self:onClose()
	end
	return false
end

function FloatingDictionaryButtonSettingsPopup:onSwipePage(_arg, ges)
	-- Ignore swipes that started outside the card (e.g. dismissing via
	-- swipe elsewhere on screen shouldn't also page the Font list).
	if not self.on_swipe or not ges or not ges.direction or not ges.pos then
		return false
	end
	if not (self.card and self.card.dimen and ges.pos:intersectWith(self.card.dimen)) then
		return false
	end
	return self.on_swipe(ges.direction)
end

-- FloatingActionMenu -----------------------------------------------------
-- Kobo-style "Highlight / Add Note" card shown alongside the dictionary
-- definition popup for a selection. Positioned right against the selection
-- itself -- just above it or just below it (see anchor_top, decided as the
-- edge *opposite* wherever the dictionary card ends up, via shouldAnchorTop)
-- -- horizontally centered on the selection's own bounding box (clamped to
-- stay fully on screen), rather than floating at the screen edge like the
-- full-width dictionary card does. This matches the look of KOReader's own
-- native "Highlight / Add Note / Search" prompt (ReaderHighlight
-- :showHighlightPrompt): a compact box that hugs the selected text, italic
-- centered labels, a thin separator line between rows.
--
-- Still reuses this file's shared style tokens rather than hardcoding new
-- ones -- the same getPopupStyleLayout() constants (border thickness/color,
-- radius, separator color, outer screen margin), the same FrameContainer
-- card shape, the same FloatingDictAnim.animateShow/animateClose wipe
-- transition, and the same PreviewButton widget every other button row in
-- this file already uses -- so it still reads as part of the same coherent
-- UI, just positioned the way the native prompt is instead of as an
-- edge-to-edge bar.
local FloatingActionMenu = InputContainer:extend({
	actions = nil, -- ordered list of { text = "...", callback = function() ... end }
	anchor_top = false, -- true floats above the selection; false (default) floats below it
	boxes = nil, -- selection boxes (screen-space, same shape showDict/onLookupWord receive), used to hug the card to the actual selection instead of a screen edge
	popup_position_mode = nil, -- "near_word" (default) or "screen_edge" -- see the matching field on FloatingDictionaryPopup above; accepted for compatibility but NOT used by this menu: it always hugs the selection, even in "screen_edge" mode (only the dictionary card goes to the edge)
	close_callback = nil,
	plugin = nil, -- the owning FloatingDictionary instance; used to (a) read the dictionary's own font, and (b) find the dictionary card's current dimen so taps over it aren't swallowed and this menu never overlaps it unnecessarily
	style_id = nil, -- popup presentation style id; see getPopupStyleLayout
	border_thickness = nil, -- falls back to POPUP_BORDER_THICKNESS_DEFAULT
	border_color = nil, -- falls back to POPUP_BORDER_DARKNESS_DEFAULT's color
	font_size = nil, -- falls back to UI_FONT_SIZE; normally the dictionary's own getPopupFontSize()
})

function FloatingActionMenu:init()
	local layout = getPopupStyleLayout(self.style_id)
	local screen_width = Screen:getWidth()
	local screen_height = Screen:getHeight()

	if Device:isTouchDevice() then
		local range = Geom:new({ x = 0, y = 0, w = screen_width, h = screen_height })
		self.ges_events = {
			TapClose = { GestureRange:new({ ges = "tap", range = range }) },
			-- This menu never itself responds to swipe/hold -- it's a
			-- static list of buttons, not a paginated or text-selectable
			-- widget. These are registered ANYWAY (rather than left
			-- unregistered) and always immediately return false (see
			-- onSwipeFollow/onHoldPassthrough below): leaving them
			-- unregistered was not enough to keep them from being
			-- swallowed by this menu's own full-screen tap range, which is
			-- exactly what broke swipe-to-change-dictionary and
			-- hold-to-select-text inside the dictionary card underneath.
			-- Explicitly registering + explicitly returning false is the
			-- reliable way to guarantee the event keeps propagating down
			-- to that dictionary popup instead.
			SwipeFollow = { GestureRange:new({ ges = "swipe", range = range }) },
			HoldStartText = { GestureRange:new({ ges = "hold", range = range }) },
			HoldPanText = { GestureRange:new({ ges = "hold_pan", range = range }) },
			HoldReleaseText = { GestureRange:new({ ges = "hold_release", range = range }) },
		}
	end

	if Device:hasKeys() then
		self.key_events = {
			Close = { { Device.input.group.Back } },
		}
	end

	local edge_margin = layout.card_outer_bottom_margin
	local border_thickness = self.border_thickness or POPUP_BORDER_THICKNESS_DEFAULT
	local border_color = self.border_color or Blitbuffer.Color8(math.floor((1 - POPUP_BORDER_DARKNESS_DEFAULT) * 255 + 0.5))
	local font_size = self.font_size or UI_FONT_SIZE
	local row_height = Screen:scaleBySize(46 * (font_size / UI_FONT_SIZE) * (layout.button_height_scale or 1))
	-- Small horizontal margin only, on top of the padding PreviewButton
	-- already bakes into label_width below -- this menu should hug the
	-- longest label (e.g. "Highlight") rather than pad it out with extra
	-- empty space on either side.
	local row_padding_h = Screen:scaleBySize(4) -- inside the card, left/right of each label
	-- Only a small safety floor (not a target width): this menu is meant to
	-- hug the longest button label, not pad every row out to some fixed
	-- minimum width -- a big min_row_width was exactly what left noticeable
	-- empty space on either side of short labels like "Note" or "Save".
	local min_row_width = Screen:scaleBySize(56)
	-- Only a screen-fit ceiling now (was 62% of the screen, which could clip a
	-- long custom Button Text with "..."): a label is always shown in full.
	local max_card_width = screen_width - 2 * layout.card_outer_side_margin

	-- Same font (family + size) the dictionary card itself uses -- see
	-- getDocFontFace, used identically by buildPreviewPayload for the
	-- dictionary's own text -- so the two cards always stay visually in
	-- sync with no separate font setting of their own.
	local face = getDocFontFace(self.plugin, font_size)

	-- Size the card to its own content (longest label) rather than
	-- stretching edge to edge: measure each label once, up front, so every
	-- row shares one common width and the separator lines line up exactly
	-- with the card's inner edges.
	--
	-- PreviewButton subtracts its OWN internal padding (Size.padding.button
	-- on each side) from whatever width it's given to compute the label's
	-- max_width -- so sizing the row to exactly label_width left no room
	-- for that padding, and the longest label's own button ended up
	-- clipping its own text with an ellipsis. Add that padding back (plus a
	-- little extra breathing room) here so the measured width and the
	-- button's actual available text width always agree.
	local label_width = 0
	for _, action in ipairs(self.actions or {}) do
		local probe = TextWidget:new({ text = action.text or "", face = face })
		local w = probe:getSize().w or 0
		probe:free()
		if w > label_width then
			label_width = w
		end
	end
	label_width = label_width + 2 * Size.padding.button + Screen:scaleBySize(2)

	local row_width = math.max(min_row_width, label_width)
	row_width = math.min(row_width, max_card_width - 2 * row_padding_h - 2 * border_thickness)

	-- Full inner width of the card (everything inside the border, including
	-- the horizontal margin around each button) -- separators span exactly
	-- this width, so they touch the left/right border on both ends instead
	-- of stopping short of it the way they would if they only spanned the
	-- narrower button width.
	local full_row_width = row_width + 2 * row_padding_h

	local rows = {}
	for index, action in ipairs(self.actions or {}) do
		if index > 1 then
			-- Same thickness as the card's own outer border (not the
			-- thinner shared button_row_separator_width the full-width
			-- dictionary popup uses) and spanning the full card width
			-- edge-to-edge, so the menu reads as one integrated piece
			-- rather than a border with shorter internal rules.
			table.insert(rows, LineWidget:new({
				background = border_color,
				dimen = Geom:new({ w = full_row_width, h = border_thickness }),
			}))
		end
		local button = PreviewButton:new({
			text = action.text,
			face = face,
			align = "center", -- centered label, like the native prompt's rows
			bold = false,
			width = row_width,
			no_truncate = true,
			height = row_height,
			show_parent = self,
			callback = action.callback,
		})
		-- The horizontal margin around the button now lives here, on the
		-- row itself, instead of as padding on the outer FrameContainer --
		-- that's what lets the separator LineWidget above span the full
		-- card width while the button underneath it still keeps its own
		-- small inset.
		table.insert(rows, HorizontalGroup:new({
			HorizontalSpan:new({ width = row_padding_h }),
			button,
			HorizontalSpan:new({ width = row_padding_h }),
		}))
	end

	self.card = FrameContainer:new({
		background = Blitbuffer.COLOR_WHITE,
		bordersize = border_thickness,
		color = border_color,
		radius = layout.card_radius,
		padding_left = 0,
		padding_right = 0,
		padding_top = 0,
		padding_bottom = 0,
		VerticalGroup:new(rows),
	})

	local card_size = self.card:getSize()
	local card_w = card_size.w or 0
	local card_h = card_size.h or 0
	local screen_margin = layout.card_outer_side_margin

	-- Bounding box of the actual selection, in screen coordinates (same
	-- boxes showDict/onLookupWord receive): lets the card hug the selection
	-- itself -- just above or just below it -- instead of floating all the
	-- way at the screen edge like the full-width dictionary card does.
	-- Always computed, regardless of popup_position_mode: the "screen_edge"
	-- mode only applies to the big dictionary card. This small menu keeps
	-- hugging the selection even then -- otherwise, with the dictionary
	-- card flush against one edge, the menu was pushed to the *opposite*
	-- screen edge, far away from the selected word (bug report).
	local sel_left, sel_right, sel_top, sel_bottom
	for _, box in ipairs(self.boxes or {}) do
		if type(box) == "table" and box.x and box.y and box.w and box.h then
			local x0, x1 = box.x, box.x + box.w
			local y0, y1 = box.y, box.y + box.h
			sel_left = sel_left and math.min(sel_left, x0) or x0
			sel_right = sel_right and math.max(sel_right, x1) or x1
			sel_top = sel_top and math.min(sel_top, y0) or y0
			sel_bottom = sel_bottom and math.max(sel_bottom, y1) or y1
		end
	end

	-- The dictionary card's own current on-screen rectangle, when available,
	-- so tier 2/3 below can avoid actually overlapping it ("sin
	-- reemplazarlo"). Not always present (e.g. very first paint before the
	-- dictionary card has ever been drawn), in which case every dict-overlap
	-- check below simply treats it as "no dictionary to avoid".
	local dict_popup = self.plugin and self.plugin.current_popup
	local dict_dimen = dict_popup and dict_popup.container and dict_popup.container.dimen

	local function overlapsDict(y)
		if not dict_dimen then
			return false
		end
		local card_top, card_bottom = y, y + card_h
		local dict_top, dict_bottom = dict_dimen.y, dict_dimen.y + dict_dimen.h
		return card_top < dict_bottom and card_bottom > dict_top
	end

	local target_x, target_y
	if sel_left and sel_right and sel_top and sel_bottom then
		-- Hugging gap between the card and the selection -- small on
		-- purpose, so the card reads as pointing at the selection rather
		-- than floating independently of it.
		local gap = Screen:scaleBySize(8)

		target_x = sel_left + (sel_right - sel_left) / 2 - card_w / 2
		target_x = math.max(screen_margin, math.min(target_x, screen_width - card_w - screen_margin))

		-- Positioning priority (see feature request #4):
		--   1. Opposite side from the dictionary (the normal case).
		--   2. Same side as the dictionary, stacked next to its card
		--      instead of overlapping it.
		--   3. Overlap the selection itself, but stay fully on screen.
		--   4. Centered on the selection, as an absolute last resort.
		local top_candidate = sel_top - gap - card_h
		local bottom_candidate = sel_bottom + gap
		local fits_top = top_candidate >= screen_margin
		local fits_bottom = (bottom_candidate + card_h) <= (screen_height - screen_margin)

		if self.anchor_top and fits_top and not overlapsDict(top_candidate) then
			-- Tier 1, anchored top.
			target_y = top_candidate
		elseif not self.anchor_top and fits_bottom and not overlapsDict(bottom_candidate) then
			-- Tier 1, anchored bottom.
			target_y = bottom_candidate
		else
			-- Tier 2: try the dictionary's own side instead, stacked flush
			-- against its card rather than on top of it.
			local same_side_candidate = self.anchor_top and bottom_candidate or top_candidate

			if overlapsDict(same_side_candidate) then
				if same_side_candidate < dict_dimen.y then
					same_side_candidate = dict_dimen.y - gap - card_h
				else
					same_side_candidate = dict_dimen.y + dict_dimen.h + gap
				end
			end

			local same_side_fits = same_side_candidate >= screen_margin
				and (same_side_candidate + card_h) <= (screen_height - screen_margin)
				and not overlapsDict(same_side_candidate)

			if same_side_fits then
				target_y = same_side_candidate
			else
				-- Tier 3: no side has room without either running off
				-- screen or replacing the dictionary card -- allow
				-- overlapping the selection itself instead, clamped fully
				-- on screen (this is what "superponerse parcialmente" means
				-- here: the card stays whole and visible, just possibly
				-- over the highlighted text).
				target_y = self.anchor_top and top_candidate or bottom_candidate
				target_y = math.max(screen_margin, math.min(target_y, screen_height - card_h - screen_margin))

				-- Tier 4: even a fully on-screen position isn't enough room
				-- (card taller than the whole usable screen height, an
				-- extreme edge case) -- center directly on the selection.
				if card_h > (screen_height - 2 * screen_margin) then
					target_y = sel_top + (sel_bottom - sel_top) / 2 - card_h / 2
					target_y = math.max(screen_margin, math.min(target_y, screen_height - card_h - screen_margin))
				end
			end
		end
	else
		-- No usable selection boxes (shouldn't normally happen, but keep a
		-- safe fallback): behave like before, anchored near the screen edge
		-- opposite whichever edge_margin gives, centered horizontally.
		target_x = math.max(screen_margin, (screen_width - card_w) / 2)
		target_y = self.anchor_top and edge_margin or (screen_height - card_h - edge_margin)
	end

	self[1] = VerticalGroup:new({
		VerticalSpan:new({ width = math.floor(target_y) }),
		HorizontalGroup:new({
			HorizontalSpan:new({ width = math.floor(target_x) }),
			self.card,
		}),
	})
end

function FloatingActionMenu:onShow()
	UIManager:setDirty(self, function()
		return "ui", self.card.dimen
	end)
end


function FloatingActionMenu:onCloseWidget()
	UIManager:setDirty(self, function()
		return "partial", self.card.dimen
	end)
end

function FloatingActionMenu:onClose()
	UIManager:close(self)
	if self.close_callback then
		return self.close_callback()
	end
	return true
end

-- Always let swipe/hold gestures fall straight through to whatever's
-- underneath -- normally the dictionary card's own swipe-to-change-
-- dictionary gesture, or its hold-to-select-text-for-lookup gesture. This
-- menu never has a use for any of these itself.
function FloatingActionMenu:onSwipeFollow(_arg, _ges)
	return false
end

function FloatingActionMenu:onHoldStartText(_arg, _ges)
	return false
end

function FloatingActionMenu:onHoldPanText(_arg, _ges)
	return false
end

function FloatingActionMenu:onHoldReleaseText(_arg, _ges)
	return false
end

-- Tap-outside-to-close, but careful never to swallow a tap meant for the
-- dictionary card shown alongside this menu (see feature request #2): a tap
-- lands in exactly one of three places, and only the third one is ours to
-- consume.
function FloatingActionMenu:onTapClose(_arg, ges)
	if not (ges and ges.pos) then
		return false
	end

	-- 1. Tap landed on our own card (one of its buttons): let it fall
	-- through to the button's own tap handling.
	if self.card and self.card.dimen and not ges.pos:notIntersectWith(self.card.dimen) then
		return false
	end

	-- 2. Tap landed on the dictionary card shown alongside this menu (its
	-- own buttons, swipe-to-change-dictionary zone, etc.): never swallow
	-- that here. Returning false lets it propagate down to the dictionary
	-- popup underneath, which handles it itself -- this is what keeps the
	-- dictionary fully interactive while this menu is still open, instead
	-- of this menu's full-screen catch-all eating every tap not meant for
	-- it.
	local dict_popup = self.plugin and self.plugin.current_popup
	local dict_dimen = dict_popup and dict_popup.container and dict_popup.container.dimen
	if dict_dimen and not ges.pos:notIntersectWith(dict_dimen) then
		return false
	end

	-- 3. Truly outside both boxes: close this menu (and only this menu --
	-- consuming the event here means a *separate*, later tap is needed to
	-- also close the dictionary, exactly the requested close order).
	return self:onClose()
end

-- Plugin lifecycle -----------------------------------------------------------

function FloatingDictionary:init()
	self.enabled = self:isPreviewEnabled()
	self.current_popup = nil -- kept for backwards compatibility; always mirrors the stack's top
	self.popup_stack = {} -- ordered list of currently shown preview cards, bottom to top
	self.original_showDict = nil
	self.patched_dictionary = nil
	self.opening_original_popup = false
	self.native_dict_popup_active = false
	self.native_dict_popup_count = 0
	self.selection_snapshot = nil
	self.plugin_icon_cache = {}
	self.close_review_popup = nil
	self._suspended = false
	self.pending_word_review_task = nil
	self.action_menu_popup = nil -- currently shown FloatingActionMenu (Highlight/Add Note card for a phrase selection), if any

	-- Cascade state: ordered list of frames { word, results, boxes, link,
	-- dict_close_callback } representing the trail of lookups in the current
	-- session, plus the dict_self/anchor decided by the *root* lookup (reused
	-- for every cascaded step so the card doesn't jump top/bottom mid-trail).
	self.cascade_history = {}
	self.cascade_anchor_top = false
	self.cascade_dict_self = nil
	self.pending_cascade_step = false -- set true right before triggering a lookup from a held/selected word inside a popup, so showPreview treats it as a cascade push instead of a fresh root lookup

	-- Word review: guards against onReaderReady firing more than once for
	-- the same book-open (KOReader can, in some flows, re-fire ready events,
	-- e.g. after certain settings changes). Only onReaderReady checks/sets
	-- this -- onResume deliberately ignores it, since the requested behavior
	-- there is "show the popup every single time the device wakes up",
	-- however many times that happens during one reading session.
	self.word_review_shown_for_this_book = false

	if self.ui and self.ui.menu then
		self.ui.menu:registerToMainMenu(self)
	end

	-- Everything below assumes a real reader session (self.ui.document,
	-- self.ui.dictionary, self.ui.highlight, ...); none of that exists when
	-- this plugin is loaded docless from the file browser (item 16), so it
	-- is skipped entirely in that case -- the docless menu built by
	-- addToMainMenu below only ever calls into WordReview, which already
	-- tolerates a nil/missing document.
	if self.ui and self.ui.document then
		self:patchDictionary()
		self:patchFastDict()
		self:patchHighlightMenu()
		self:patchHoldRelease()
	end
end

-- Fired once by KOReader after a document has finished loading and the
-- reader UI is fully ready. This -- not onShowingReader or page-turn events
-- -- is the single correct hook for "just opened this book": it fires
-- exactly once per open (including re-opening a book that was just closed),
-- and never fires again on ordinary page turns or while reading, which is
-- exactly the behavior requested for the review popup.
function FloatingDictionary:onReaderReady()
	if self.word_review_shown_for_this_book then
		return
	end
	self.word_review_shown_for_this_book = true
	self:scheduleWordReview(false)
end

-- Fired by KOReader every time the device wakes up from suspend (sleep),
-- whether or not a book was ever closed in between -- this is the correct,
-- documented hook for "device went to sleep, then woke back up" (confirmed
-- against KOReader's own AutoSuspend/AutoWarmth plugins, which use this same
-- event for their own onResume housekeeping). Unlike onReaderReady, this is
-- deliberately NOT gated by word_review_shown_for_this_book: the requested
-- behavior is one popup per wake-up, every single time the device resumes
-- (even if it was asleep for only a few seconds), not just once per book
-- session.
--
-- Scheduled with a short scheduleIn delay rather than nextTick/immediately:
-- right after a resume, KOReader is still closing the screensaver widget,
-- repainting the screen, and re-enabling input handling (all logged
-- separately, slightly after the Resume event itself fires) -- showing the
-- popup immediately races that in-progress teardown and can result in it
-- being covered or its first paint discarded, which is why it previously
-- appeared not to show up at all. A short delay lets that settle first.
function FloatingDictionary:onResume()
	self._suspended = false
	self:scheduleWordReview(true)
end

-- Fired by KOReader right before/when the device goes to sleep (screen off,
-- suspend, or lock). Without this, any floating dictionary popup(s) left open
-- at suspend time stay in UIManager's window stack: the screen simply turns
-- back on later with them still there. Repeating the screen-off/screen-on
-- cycle without ever dismissing a popup in between would then let a new
-- lookup stack a fresh popup on top of the still-open old one(s) each time,
-- producing the duplicated/overlapping popups described in the bug report.
--
-- popCard() (used elsewhere for a normal tap-outside/swipe/Back dismissal)
-- closes the *entire* cascade stack in one call, however many cards are
-- currently open, so this is robust regardless of how many popups have
-- accumulated or how many suspend/resume cycles have happened. It's wrapped
-- in pcall so a failure here (e.g. nothing open, or a widget already mid
-- teardown) can never block or break the suspend process itself.
function FloatingDictionary:onSuspend()
	self._suspended = true

	-- Cancel any word-review popup still waiting on its 1s post-resume delay
	-- (scheduleWordReview/onResume). Without this, a quick screen-off ->
	-- screen-on -> screen-off again inside that window would let the
	-- scheduled task fire *after* this suspend, popping up a brand new
	-- review card while the screen is off -- which then survives straight
	-- through to the next wake, exactly like the bug being fixed here.
	if self.pending_word_review_task then
		pcall(function()
			UIManager:unschedule(self.pending_word_review_task)
		end)
		self.pending_word_review_task = nil
	end

	if self.popup_stack and #self.popup_stack > 0 then
		pcall(function()
			self:popCard()
		end)
	end
	-- The "Word to review" popup (shown by WordReview:maybeShowReview via
	-- showReviewPopup) is deliberately its own self-contained card, kept
	-- outside popup_stack/cascade_history, so popCard() above never touches
	-- it. Close it separately here for the same reason: otherwise it would
	-- survive a screen-off/screen-on cycle exactly like the bug being fixed,
	-- and could pile up alongside/underneath a new one shown on the next wake.
	if self.close_review_popup then
		pcall(self.close_review_popup)
	end
end

-- Shared by onReaderReady and onResume. immediate_call decides how long to
-- wait before actually looking up and showing the review popup:
--   * onReaderReady (book just opened): the reader's own initial page has
--     already painted by the time this fires, so a same-tick nextTick is
--     enough to avoid racing that one paint.
--   * onResume (device just woke up): several more KOReader-internal steps
--     (screensaver close, repaint, input handling restore) are still
--     in-flight right as Resume fires, so a slightly longer, explicit delay
--     is used instead to reliably land after all of that has settled.
function FloatingDictionary:scheduleWordReview(is_resume)
	local trigger = is_resume and "resume" or "open"
	local function doShow()
		self.pending_word_review_task = nil
		-- If the device suspended again while this was still waiting to
		-- fire (e.g. screen turned off, briefly on, then off again inside
		-- the 1s delay below), don't show a brand new popup into a screen
		-- that's already off again -- it would otherwise leak straight
		-- through into the next wake-up exactly like the bug being fixed.
		if self._suspended then
			return
		end
		local ok, err = pcall(function()
			WordReview:maybeShowReview(self, trigger)
		end)
		if not ok then
			logger.warn("FloatingDictionary: word review failed:", err)
		end
	end

	if is_resume then
		self.pending_word_review_task = doShow
		UIManager:scheduleIn(1, doShow)
	else
		UIManager:nextTick(doShow)
	end
end

function FloatingDictionary:addToMainMenu(menu_items)
	if not (self.ui and self.ui.document) then
		-- Docless (file browser) context: a much simpler menu than the full
		-- reader one below -- just the two entries requested, both opening
		-- the same Word Review screen (which, with no book open, only shows
		-- the All/Mastered tabs -- see WordReview:showManageWordsScreen).
		--
		-- text_func (not a static text string) so this label re-translates
		-- live on every menu open, the same way the sub_item_table_func
		-- submenus below already do -- addToMainMenu itself only runs once
		-- per reading session, so a plain `text = _(...)` would freeze on
		-- whatever language was active the first time the menu was built,
		-- even after switching languages from the settings menu.
		menu_items.floatingdictionary = {
			text_func = function() return _("Floating Dictionary") end,
			sorting_hint = "setting",
			sub_item_table = {
				{
					text_func = function() return _("Word Review") end,
					keep_menu_open = true,
					callback = function()
						WordReview:showManageWordsScreen(self)
					end,
				},
				{
					text_func = function() return _("Check for updates") end,
					keep_menu_open = true,
					callback = function()
						Updater.checkForUpdates(false)
					end,
				},
			},
		}
		return
	end

	-- Every label below uses text_func rather than a static text string for
	-- the same reason as the docless branch above: addToMainMenu builds
	-- this table once per session, so only text_func (re-evaluated live by
	-- the Menu widget on every open) keeps these labels in sync with the
	-- language the user currently has selected -- the same approach already
	-- used by each sub_item_table_func submenu's own dynamic entries (e.g.
	-- the "Language: %1" row in genAppearanceMenu).
	menu_items.floatingdictionary = {
		text_func = function() return _("Floating Dictionary") end,
		sorting_hint = "setting",
		sub_item_table = {
			{
				text_func = function() return _("Enable Floating Dictionary") end,
				checked_func = function()
					return self:isPreviewEnabled()
				end,
				callback = function()
					self:setPreviewEnabled(not self:isPreviewEnabled())
				end,
			},
			{
				text_func = function() return _("Check for updates") end,
				keep_menu_open = true,
				separator = true,
				callback = function()
					Updater.checkForUpdates(false)
				end,
			},
			{
				text_func = function() return _("Appearance") end,
				sub_item_table_func = function()
					return self:genAppearanceMenu()
				end,
			},
			{
				text_func = function() return _("Dictionary") end,
				sub_item_table_func = function()
					return self:genDictionaryMenu()
				end,
			},
			{
				text_func = function() return _("Context menu") end,
				sub_item_table_func = function()
					return self:genContextMenuSettingsMenu()
				end,
			},
			{
				text_func = function() return _("Word Review") end,
				sub_item_table_func = function()
					return WordReview:genMenu(self)
				end,
			},
		},
	}
end

-- Settings menu, reorganized into logical groups -------------------------
--
-- The flat list of settings this plugin has accumulated over time is
-- regrouped here into a handful of named submenus (Appearance, Dictionary,
-- Context menu, Word Review) so a user can find any one setting without
-- scanning through everything else -- no settings were added, removed, or
-- had their behavior changed; only where they live in the menu changed.
-- "Enable Floating Dictionary" and "Word Review" are left at the top level
-- (see addToMainMenu above): the former is the plugin's master on/off
-- switch and the latter is already its own self-contained group (see
-- WordReview:genMenu), so neither benefits from being nested one level
-- deeper.

-- Appearance: everything about how the popup/card itself looks -- preview
-- language, fonts, colors/borders, card size, popup style, the highlight
-- styles it absorbed from KOReader's own Highlights menu, and the card
-- transition animation toggle.
-- NOTE: The old "Display mode" entry (Personal / Minimal / Full / Language
-- learner) has been removed from this menu (and from the plugin entirely).
-- Popup style now governs Kindle layout (Dictionary-first tab row) and
-- visibility continues to be driven solely by "Buttons shown in preview".
function FloatingDictionary:genAppearanceMenu()
	return {
		{
			text_func = function()
				for _idx, lang in ipairs(L10n.AVAILABLE_LANGUAGES) do
					if lang.code == L10n.getLanguage() then
						return T(_("Language: %1"), lang.name)
					end
				end
				return _("Language")
			end,
			sub_item_table_func = function()
				return self:genLanguageMenu()
			end,
			separator = true,
		},
		{
			text_func = function()
				local override = self:getFontFamilyOverride()
				if override then
					return T(_("Preview font: %1"), override)
				end
				return _("Preview font")
			end,
			sub_item_table_func = function()
				return self:genFontFamilyMenu()
			end,
		},
		{
			text_func = function()
				for _idx, style in ipairs(POPUP_STYLES) do
					if style.id == self:getPopupStyle() then
						return T(_("Popup style: %1"), style.text)
					end
				end
				return _("Popup style")
			end,
			sub_item_table_func = function()
				return self:genPopupStyleMenu()
			end,
		},
		{
			text_func = function()
				local label = self:getPopupPositionMode() == POPUP_POSITION_SCREEN_EDGE
					and _("Screen edge") or _("Near word")
				return T(_("Popup position: %1"), label)
			end,
			sub_item_table = {
				{
					text = _("Near word (hug the selection)"),
					radio = true,
					checked_func = function()
						return self:getPopupPositionMode() == POPUP_POSITION_NEAR_WORD
					end,
					callback = function()
						self:setPopupPositionMode(POPUP_POSITION_NEAR_WORD)
					end,
				},
				{
					text = _("Screen edge (top/bottom, always)"),
					radio = true,
					checked_func = function()
						return self:getPopupPositionMode() == POPUP_POSITION_SCREEN_EDGE
					end,
					callback = function()
						self:setPopupPositionMode(POPUP_POSITION_SCREEN_EDGE)
					end,
				},
			},
			separator = true,
		},
		{
			text_func = function()
				local percent = math.floor(self:getCardHeightRatio() * 100 + 0.5)
				return T(_("Card height: %1 % of screen"), percent)
			end,
			keep_menu_open = true,
			callback = function(touchmenu_instance)
				self:showCardHeightDialog(touchmenu_instance)
			end,
		},
		{
			text_func = function()
				return T(_("Popup font size: %1"), self:getPopupFontSize())
			end,
			keep_menu_open = true,
			callback = function(touchmenu_instance)
				self:showPopupFontSizeDialog(touchmenu_instance)
			end,
		},
		{
			text_func = function()
				return T(_("Popup border thickness: %1"), self:getPopupBorderThickness())
			end,
			keep_menu_open = true,
			callback = function(touchmenu_instance)
				self:showPopupBorderThicknessDialog(touchmenu_instance)
			end,
		},
		{
			text_func = function()
				local percent = math.floor(self:getPopupBorderDarkness() * 100 + 0.5)
				return T(_("Popup border darkness: %1 %"), percent)
			end,
			keep_menu_open = true,
			callback = function(touchmenu_instance)
				self:showPopupBorderDarknessDialog(touchmenu_instance)
			end,
			separator = true,
		},
		{
			-- Absorbs KOReader's own "Highlights" menu (style, color,
			-- gray opacity, line height, note marker, "apply to all",
			-- and the PDF write-in toggle) so it lives inside Floating
			-- Dictionary instead of appearing as its own top-level menu.
			-- self.native_highlight_sub_items (captured elsewhere, see
			-- genMergedHighlightStylesMenu below) holds the actual
			-- sub_item_table that ReaderHighlight:addToMainMenu() built,
			-- so this still works correctly regardless of where in this
			-- plugin's own menu the entry itself lives.
			text = _("Highlight styles"),
			sub_item_table_func = function()
				return self:genMergedHighlightStylesMenu()
			end,
		},
		{
			text = _("Enable card transition animations"),
			checked_func = function()
				return self:areAnimationsEnabled()
			end,
			callback = function()
				self:setAnimationsEnabled(not self:areAnimationsEnabled())
			end,
		},
	}
end

-- Dictionary: the lookup engine itself -- which installed dictionaries are
-- consulted and in what order, plus the FastDict fast-lookup toggle.
function FloatingDictionary:genDictionaryMenu()
	return {
		{
			text = _("Dictionary order"),
			sub_item_table_func = function()
				return self:genDictionaryOrderMenu()
			end,
			separator = true,
		},
		{
			text_func = function()
				if self:isFastDictEnabled() then
					return _("Fast lookups (FastDict): on")
				end
				return _("Fast lookups (FastDict): off")
			end,
			sub_item_table_func = function()
				return self:genFastDictMenu()
			end,
		},
	}
end

-- Context menu: the small action menu shown on text selection -- which
-- buttons it offers, which of those show in the floating preview footer,
-- and whether other installed dictionary plugins may also add their own
-- buttons there.
function FloatingDictionary:genContextMenuSettingsMenu()
	return {
		{
			text = _("Buttons shown in preview"),
			sub_item_table_func = function()
				self._ext_actions = nil
				return self:genVisibleActionsMenu()
			end,
		},
		{
			text = _("Enable small menu"),
			checked_func = function()
				return self:isSmallMenuEnabled()
			end,
			callback = function()
				self:setSmallMenuEnabled(not self:isSmallMenuEnabled())
			end,
			help_text = _("Show the small Highlight / Add Note / Save for review menu next to a selection. This is independent from the floating dictionary card above: you can turn either one off on its own."),
		},
		{
			text = _("Small menu buttons"),
			sub_item_table_func = function()
				return self:genSmallMenuButtonsMenu()
			end,
			separator = true,
		},
		{
			text = _("Other plugins"),
			sub_item_table_func = function()
				self._ext_actions = nil
				return self:genOtherPluginsMenu()
			end,
			separator = true,
		},
		{
			text = _("Smart Highlight"),
			checked_func = function()
				return self:isSmartHighlightEnabled()
			end,
			callback = function()
				self:setSmartHighlightEnabled(not self:isSmartHighlightEnabled())
			end,
			help_text = _("Treat a 2+ word selection as a highlight instead of a dictionary lookup. The text is highlighted instantly with no popup, using your current highlight settings. Single words (including hyphenated ones like well-known) are unaffected. When this is off, multi-word selections follow KOReader's own \"long-press on text\" setting instead, exactly as if this plugin were not installed."),
		},
	}
end

function FloatingDictionary:areAnimationsEnabled()
	return G_reader_settings:nilOrTrue(SETTING_ANIMATIONS_ENABLED)
end

function FloatingDictionary:setAnimationsEnabled(enabled)
	G_reader_settings:saveSetting(SETTING_ANIMATIONS_ENABLED, enabled and true or false)
end

function FloatingDictionary:isPreviewEnabled()
	return G_reader_settings:nilOrTrue(SETTING_ENABLED)
end

function FloatingDictionary:setPreviewEnabled(enabled)
	self.enabled = enabled and true or false
	G_reader_settings:saveSetting(SETTING_ENABLED, self.enabled)
end

-- Popup text size, chosen from the fixed POPUP_FONT_SIZES list in the
-- settings menu. Persisted so it's remembered across lookups and app
-- restarts. Only affects the word/meta/definition text (rendered via CSS)
-- and the footer buttons, which scale proportionally to it.
function FloatingDictionary:getPopupFontSize()
	local saved = G_reader_settings:readSetting(SETTING_POPUP_FONT_SIZE)
	if type(saved) ~= "number" then
		return POPUP_FONT_SIZE_DEFAULT
	end
	for _, size in ipairs(POPUP_FONT_SIZES) do
		if size == saved then
			return saved
		end
	end
	return POPUP_FONT_SIZE_DEFAULT
end

function FloatingDictionary:setPopupFontSize(size)
	local valid = POPUP_FONT_SIZE_DEFAULT
	for _, candidate in ipairs(POPUP_FONT_SIZES) do
		if candidate == size then
			valid = size
			break
		end
	end
	G_reader_settings:saveSetting(SETTING_POPUP_FONT_SIZE, valid)
	return valid
end

-- Card height, as a fraction of the screen height. Persisted so it's
-- remembered across lookups and app restarts. Lets the user fit the card to
-- small screens (e.g. 6" readers) or large ones (10"+ tablets).
function FloatingDictionary:getCardHeightRatio()
	local saved = G_reader_settings:readSetting(SETTING_CARD_HEIGHT_RATIO)
	if type(saved) ~= "number" then
		return PANEL_MAX_HEIGHT_RATIO
	end
	return math.max(CARD_HEIGHT_RATIO_MIN, math.min(CARD_HEIGHT_RATIO_MAX, saved))
end

function FloatingDictionary:setCardHeightRatio(ratio)
	ratio = math.max(CARD_HEIGHT_RATIO_MIN, math.min(CARD_HEIGHT_RATIO_MAX, ratio or PANEL_MAX_HEIGHT_RATIO))
	G_reader_settings:saveSetting(SETTING_CARD_HEIGHT_RATIO, ratio)
	return ratio
end

-- Popup position mode ("near_word" or "screen_edge") -- see
-- SETTING_POPUP_POSITION_MODE above for what each means. Same
-- valid-value-guarding pattern as getSaveDestination: an unrecognized or
-- unset saved value falls back to the default rather than being trusted
-- as-is.
function FloatingDictionary:getPopupPositionMode()
	-- The Kindle popup style reproduces a full-width, screen-edge-docked
	-- panel (see the reference screenshot) rather than a card floating next
	-- to the selected word, so it always forces "screen_edge" regardless of
	-- the user's saved position-mode preference -- the same way it already
	-- forces its own square corners/typography independently of user
	-- settings. Switching back to Classic or Kobo restores whatever
	-- position mode was saved.
	if self:getPopupStyle() == POPUP_STYLE_KINDLE then
		return POPUP_POSITION_SCREEN_EDGE
	end
	local saved = G_reader_settings:readSetting(SETTING_POPUP_POSITION_MODE)
	if type(saved) == "string" and VALID_POPUP_POSITION_MODES[saved] then
		return saved
	end
	return POPUP_POSITION_NEAR_WORD
end

function FloatingDictionary:setPopupPositionMode(mode)
	if not VALID_POPUP_POSITION_MODES[mode] then
		mode = POPUP_POSITION_NEAR_WORD
	end
	G_reader_settings:saveSetting(SETTING_POPUP_POSITION_MODE, mode)
	return mode
end


-- they're remembered across lookups and app restarts. Applied to every
-- dictionary popup card (see getPopupBorderColor below for the darkness ->
-- color conversion).
function FloatingDictionary:getPopupBorderThickness()
	local saved = G_reader_settings:readSetting(SETTING_POPUP_BORDER_THICKNESS)
	if type(saved) ~= "number" then
		return POPUP_BORDER_THICKNESS_DEFAULT
	end
	return math.floor(math.max(POPUP_BORDER_THICKNESS_MIN, math.min(POPUP_BORDER_THICKNESS_MAX, saved)) + 0.5)
end

function FloatingDictionary:setPopupBorderThickness(thickness)
	thickness = math.floor(math.max(POPUP_BORDER_THICKNESS_MIN, math.min(POPUP_BORDER_THICKNESS_MAX, thickness or POPUP_BORDER_THICKNESS_DEFAULT)) + 0.5)
	G_reader_settings:saveSetting(SETTING_POPUP_BORDER_THICKNESS, thickness)
	return thickness
end

function FloatingDictionary:getPopupBorderDarkness()
	local saved = G_reader_settings:readSetting(SETTING_POPUP_BORDER_DARKNESS)
	if type(saved) ~= "number" then
		return POPUP_BORDER_DARKNESS_DEFAULT
	end
	return math.max(POPUP_BORDER_DARKNESS_MIN, math.min(POPUP_BORDER_DARKNESS_MAX, saved))
end

function FloatingDictionary:setPopupBorderDarkness(darkness)
	darkness = math.max(POPUP_BORDER_DARKNESS_MIN, math.min(POPUP_BORDER_DARKNESS_MAX, darkness or POPUP_BORDER_DARKNESS_DEFAULT))
	G_reader_settings:saveSetting(SETTING_POPUP_BORDER_DARKNESS, darkness)
	return darkness
end

-- Converts the persisted 0.0-1.0 darkness into the grayscale Blitbuffer
-- color used by the popup FrameContainers: 1.0 (fully dark) maps to black
-- (0), 0.0 (fully light) maps to white (255), matching how "Gray highlight
-- opacity" maps its own 0.0-1.0 setting to a paint intensity.
function FloatingDictionary:getPopupBorderColor()
	local darkness = self:getPopupBorderDarkness()
	local level = math.floor((1 - darkness) * 255 + 0.5)
	level = math.max(0, math.min(255, level))
	return Blitbuffer.Color8(level)
end

-- Language ------------------------------------------------------------------
-- Independent of KOReader's own system-language setting: this plugin reads
-- its own bundled .po files (see l10n.lua) and lets the user pick a UI
-- language for Floating Dictionary specifically. Selecting a language here
-- immediately closes and reopens the settings menu so every label already
-- on screen re-renders in the newly selected language right away.
function FloatingDictionary:genLanguageMenu()
	local items = {}
	for _idx, lang in ipairs(L10n.AVAILABLE_LANGUAGES) do
		table.insert(items, {
			text = lang.name,
			radio = true,
			checked_func = function()
				return L10n.getLanguage() == lang.code
			end,
			callback = function(touchmenu_instance)
				L10n.setLanguage(lang.code)
				if touchmenu_instance then
					touchmenu_instance:closeMenu()
				end
			end,
		})
	end
	return items
end

-- NOTE: getDisplayMode / setDisplayMode / genDisplayModeMenu have been
-- removed entirely along with the whole "Display mode" feature. Footer
-- visibility is now driven solely by isActionVisible()/isShowExternalButtonsEnabled().

-- Popup style -------------------------------------------------------------

function FloatingDictionary:getPopupStyle()
	local saved = G_reader_settings:readSetting(SETTING_POPUP_STYLE)
	for _idx, style in ipairs(POPUP_STYLES) do
		if style.id == saved then
			return saved
		end
	end
	return POPUP_STYLE_DEFAULT
end

function FloatingDictionary:setPopupStyle(style_id)
	local valid = false
	for _idx, style in ipairs(POPUP_STYLES) do
		if style.id == style_id then
			valid = true
			break
		end
	end
	if not valid then
		style_id = POPUP_STYLE_DEFAULT
	end
	G_reader_settings:saveSetting(SETTING_POPUP_STYLE, style_id)
end

-- Radio-button submenu listing the available popup presentation styles.
-- Selecting one immediately persists it and every render path re-reads
-- getPopupStyle() live (via buildPreviewPayload), so the effect is applied
-- on the very next popup shown -- no restart needed. Every current and
-- future popup feature keeps working identically under any style; only the
-- presentation (layout constants + header CSS) changes -- see the "Popup
-- style" block near the top of this file.
function FloatingDictionary:genPopupStyleMenu()
	local items = {}
	for _idx, style in ipairs(POPUP_STYLES) do
		table.insert(items, {
			text = style.text,
			radio = true,
			checked_func = function()
				return self:getPopupStyle() == style.id
			end,
			callback = function()
				self:setPopupStyle(style.id)
			end,
		})
	end
	return items
end

-- Preview font family override -------------------------------------------

-- Returns the font *name* the user picked from the settings menu, or nil if
-- they haven't picked one (in which case getDocFontFamily() falls back to
-- the book's font, then the global CRE font, then our own default).
function FloatingDictionary:getFontFamilyOverride()
	local name = G_reader_settings:readSetting(SETTING_FONT_FAMILY)
	if name and name ~= "" then
		return name
	end
	return nil
end

function FloatingDictionary:setFontFamilyOverride(name)
	if name and name ~= "" then
		G_reader_settings:saveSetting(SETTING_FONT_FAMILY, name)
	else
		G_reader_settings:delSetting(SETTING_FONT_FAMILY)
	end
end

-- Builds the "Preview font" radio-button submenu, listing every font face
-- CRE knows about (same list ReaderFont's own font menu uses) plus a
-- "Use book font" entry at the top to go back to the automatic behaviour.
function FloatingDictionary:genFontFamilyMenu()
	local items = {}

	table.insert(items, {
		text = _("Use book font (default)"),
		radio = true,
		checked_func = function()
			return self:getFontFamilyOverride() == nil
		end,
		callback = function()
			self:setFontFamilyOverride(nil)
		end,
	})

	local ok, credoc = pcall(require, "document/credocument")
	if not ok or not credoc or not credoc.engineInit then
		return items
	end
	local ok2, cre = pcall(credoc.engineInit, credoc)
	if not ok2 or not cre or not cre.getFontFaces then
		return items
	end

	local ok3, fonts = pcall(cre.getFontFaces)
	if not ok3 or not fonts then
		return items
	end
	table.sort(fonts, function(a, b)
		return a:lower() < b:lower()
	end)

	for _, font_name in ipairs(fonts) do
		local font_filename, font_faceindex = cre.getFontFaceFilenameAndFaceIndex(font_name)
		if not font_filename then
			font_filename, font_faceindex = cre.getFontFaceFilenameAndFaceIndex(font_name, nil, true)
		end

		table.insert(items, {
			text_func = function()
				local text = font_name
				if font_filename and font_faceindex and FontList and FontList.getLocalizedFontName then
					local ok4, localized = pcall(FontList.getLocalizedFontName, FontList, font_filename, font_faceindex)
					if ok4 and localized then
						text = localized
					end
				end
				return text
			end,
			radio = true,
			checked_func = function()
				return self:getFontFamilyOverride() == font_name
			end,
			callback = function()
				self:setFontFamilyOverride(font_name)
			end,
		})
	end

	items.max_per_page = 8
	return items
end

-- Fancy highlight styles menu ----------------------------------------------
-- Lists any fill/hatch style this plugin registers that ISN'T in
-- LINE_STYLE_IDS, letting the user adjust its line thickness. In practice
-- that's only solid_medium and solid_light now: every other fancy style
-- (all 7 underlines plus crosshatch, both diagonal hatches, dotted fill,
-- both grids, the thick outline, and the wavy fill) is a line/dot pattern
-- and gets its Thickness+Darkness controls folded directly into its row in
-- the native style picker instead (see genMergedHighlightStylesMenu), so a
-- style never has to be found in two different places in the menu. The two
-- solid fills stay here with nothing to show, since their look is
-- controlled by stripe density (SOLID_MEDIUM_GAP/SOLID_LIGHT_GAP in the
-- drawer above), not a line thickness or darkness.
-- This is purely a settings UI on top of the LINE_THICKNESS table defined
-- earlier in this file (used by the embedded fancy-highlight drawer); it
-- does not add, remove, or rename any style, and does not touch how styles
-- are picked when creating a highlight -- that picker is still KOReader's
-- own, listing these styles alongside the stock Shade/Invert/Underline ones
-- exactly as before.
local THICKNESS_MENU_EXCLUDED = {
	solid_medium = true,
	solid_light = true,
}

function FloatingDictionary:genFancyHighlightStylesMenu()
	local items = {}
	for _idx, style in ipairs(FANCY_HIGHLIGHT_STYLE_LIST) do
		local style_name, style_id = style[1], style[2]
		if not LINE_STYLE_IDS[style_id] and not THICKNESS_MENU_EXCLUDED[style_id] then
			table.insert(items, {
				text_func = function()
					return T(_("%1 (thickness: %2)"), style_name, LINE_THICKNESS[style_id])
				end,
				keep_menu_open = true,
				callback = function(touchmenu_instance)
					self:showFancyHighlightThicknessDialog(style_id, style_name, touchmenu_instance)
				end,
			})
		end
	end
	return items
end

-- Merged "Highlight styles" menu ---------------------------------------------
-- What actually appears under Floating Dictionary -> Highlight styles: every
-- item from KOReader's own native "Highlights" menu (captured by
-- patchHighlightMenu -- style radio buttons, "Apply to all", PDF write-in
-- toggle), in the same order, with the same checked/radio state and the
-- same callbacks -- except that any row for one of this plugin's line/dot
-- styles (LINE_STYLE_IDS -- the 7 underlines plus crosshatch, both
-- diagonal hatches, dotted fill, both grids, the thick outline, and the
-- wavy fill) is folded into a submenu right there, so picking that style
-- AND adjusting it live in exactly one place instead of two: tapping "Fine
-- underline" or "Grid" (say) opens
--   - Use this style   (the exact same select/radio action the flat row
--                        used to be -- picking a different style here
--                        behaves exactly like the old flat radio group)
--   - Darkness: X %
--   - Thickness: N px
-- and nothing else. Every other native row (native KOReader styles like
-- Lighten/Invert/Underline/Strikeout, "Apply to all", PDF write-in) is
-- left completely untouched. The two solid-fill styles (which have no line
-- or dot to adjust) still get their own flat row afterwards, via
-- genFancyHighlightStylesMenu, same as before.
-- If the native items haven't been captured yet (e.g. this submenu is
-- opened before any menu has triggered ReaderHighlight:addToMainMenu at
-- least once), only the fancy-style thickness controls are shown; opening
-- the settings menu again after that will include the native items too.
function FloatingDictionary:genMergedHighlightStylesMenu()
	local items = {}

	if self.native_highlight_sub_items then
		for _idx, item in ipairs(self.native_highlight_sub_items) do
			local style_id = nil
			local item_text = nil
			if item.radio then
				item_text = item.text
				if not item_text and type(item.text_func) == "function" then
					local ok_text, text_result = pcall(item.text_func)
					if ok_text then
						item_text = text_result
					end
				end
				if item_text then
					style_id = LINE_STYLE_NAME_TO_ID[item_text]
				end
			end

			if style_id then
				local style_name = item_text
				local select_item = item
				table.insert(items, {
					text_func = function()
						local is_selected = false
						if type(select_item.checked_func) == "function" then
							local ok_checked, result = pcall(select_item.checked_func)
							is_selected = ok_checked and result or false
						end
						if is_selected then
							return style_name .. " ★"
						end
						return style_name
					end,
					sub_item_table_func = function()
						return {
							{
								text = _("Use this style"),
								radio = true,
								checked_func = select_item.checked_func,
								callback = select_item.callback,
							},
							{
								text_func = function()
									local percent = math.floor(self:getLineDarkness(style_id) * 100 + 0.5)
									return T(_("Darkness: %1 %"), percent)
								end,
								keep_menu_open = true,
								callback = function(touchmenu_instance)
									self:showLineDarknessDialog(style_id, style_name, touchmenu_instance)
								end,
							},
							{
								text_func = function()
									return T(_("Thickness: %1 px"), LINE_THICKNESS[style_id])
								end,
								keep_menu_open = true,
								callback = function(touchmenu_instance)
									self:showFancyHighlightThicknessDialog(style_id, style_name, touchmenu_instance)
								end,
							},
						}
					end,
				})
			else
				table.insert(items, item)
			end
		end
		if #items > 0 then
			items[#items].separator = true
		end
	end

	local fancy_items = self:genFancyHighlightStylesMenu()
	for _idx, item in ipairs(fancy_items) do
		table.insert(items, item)
	end

	return items
end
-- picking the line thickness, in pixels, of a single fancy highlight style.
function FloatingDictionary:showFancyHighlightThicknessDialog(style_id, style_name, touchmenu_instance)
	local min_thickness, max_thickness = 1, 20
	local current_thickness = LINE_THICKNESS[style_id]

	local dialog
	dialog = InputDialog:new{
		title = T(_("%1 thickness"), style_name),
		description = T(
			_("Line thickness in pixels (%1-%2)."),
			min_thickness, max_thickness
		),
		input = tostring(current_thickness),
		input_type = "number",
		input_hint = T(_("%1 - %2"), min_thickness, max_thickness),
		buttons = {
			{
				{
					text = _("Cancel"),
					id = "close",
					callback = function()
						UIManager:close(dialog)
					end,
				},
				{
					text = _("Save"),
					is_enter_default = true,
					callback = function()
						local input_text = dialog:getInputText()
						local value = input_text and tonumber(input_text)
						if not value then
							UIManager:show(Notification:new{
								text = _("Please enter a valid number."),
							})
							return
						end
						local clamped = math.floor(math.max(min_thickness, math.min(max_thickness, value)) + 0.5)
						LINE_THICKNESS[style_id] = clamped
						saveFancyHighlightThickness()
						UIManager:close(dialog)
						if touchmenu_instance then
							touchmenu_instance:updateItems()
						end
					end,
				},
			},
		},
	}
	UIManager:show(dialog)
	dialog:onShowKeyboard()
end

-- Per-style line darkness (0.0-1.0), independent of thickness -- covers
-- every LINE_STYLE_IDS style (the 7 underlines plus crosshatch, both
-- diagonal hatches, dotted fill, both grids, the thick outline, and the
-- wavy fill). See lineColor in the embedded fancy-highlight drawer above
-- for how this turns into an actual paint color. Same persistence pattern
-- as LINE_THICKNESS/getPopupBorderDarkness elsewhere in this file: a
-- shared, module-level table (LINE_DARKNESS) kept in sync with
-- G_reader_settings on every change.
function FloatingDictionary:getLineDarkness(style_id)
	local value = LINE_DARKNESS[style_id]
	if type(value) ~= "number" then
		return LINE_DARKNESS_DEFAULT
	end
	return value
end

function FloatingDictionary:setLineDarkness(style_id, darkness)
	darkness = math.max(LINE_DARKNESS_MIN, math.min(LINE_DARKNESS_MAX, darkness or LINE_DARKNESS_DEFAULT))
	LINE_DARKNESS[style_id] = darkness
	saveLineDarkness()
	return darkness
end

-- Picker for one line style's darkness, same SpinWidget pattern as
-- showPopupBorderDarknessDialog below (0.0-1.0, one decimal place).
function FloatingDictionary:showLineDarknessDialog(style_id, style_name, touchmenu_instance)
	UIManager:show(SpinWidget:new{
		title_text = T(_("%1 darkness"), style_name),
		info_text = _("How dark or light this style's lines/dots are, from 0 (very light) to 1 (solid dark)."),
		value = self:getLineDarkness(style_id),
		value_min = LINE_DARKNESS_MIN,
		value_max = LINE_DARKNESS_MAX,
		value_step = LINE_DARKNESS_STEP,
		value_hold_step = LINE_DARKNESS_STEP * 2,
		precision = "%.1f",
		ok_text = _("Set"),
		callback = function(spin)
			self:setLineDarkness(style_id, spin.value)
			if touchmenu_instance then
				touchmenu_instance:updateItems()
			end
		end,
	})
end

-- Card height dialog -------------------------------------------------------
-- Small numeric input box (the same kind of widget KOReader itself uses for
-- things like font size or margins) where the user types any percentage of
-- the screen height they want the card to use, instead of picking from a
-- fixed list of presets. Lets the user fit the card to small screens (e.g.
-- 6" readers) or large ones (10"+ tablets) with a value of their choosing.
function FloatingDictionary:showCardHeightDialog(touchmenu_instance)
	local min_percent = math.floor(CARD_HEIGHT_RATIO_MIN * 100 + 0.5)
	local max_percent = math.floor(CARD_HEIGHT_RATIO_MAX * 100 + 0.5)
	local current_percent = math.floor(self:getCardHeightRatio() * 100 + 0.5)

	-- "dialog" is declared as its own local first, then assigned to the
	-- InputDialog instance. The button callbacks below reference "dialog"
	-- to close it -- they must close over *this* local, not over a global.
	-- Writing `local dialog = InputDialog:new{ ... uses dialog ... }` as a
	-- single statement is the classic bug here: the right-hand side is
	-- evaluated before the new local "dialog" comes into scope, so the
	-- callbacks would instead capture an unrelated (nil) global. The dialog
	-- would still open normally, but pressing any button would then call
	-- UIManager:close(nil), which errors inside the UI event loop and
	-- crashes KOReader back to the firmware -- exactly the symptom this is
	-- fixing.
	local dialog
	dialog = InputDialog:new{
		title = _("Card height"),
		description = T(
			_("Percentage of the screen height used by the dictionary card (%1-%2)."),
			min_percent, max_percent
		),
		input = tostring(current_percent),
		input_type = "number",
		input_hint = T(_("%1 - %2"), min_percent, max_percent),
		buttons = {
			{
				{
					text = _("Cancel"),
					id = "close",
					callback = function()
						UIManager:close(dialog)
					end,
				},
				{
					text = _("Save"),
					is_enter_default = true,
					callback = function()
						local input_text = dialog:getInputText()
						local value = input_text and tonumber(input_text)
						if not value then
							UIManager:show(Notification:new{
								text = _("Please enter a valid number."),
							})
							return
						end
						local clamped_percent = math.max(min_percent, math.min(max_percent, value))
						self:setCardHeightRatio(clamped_percent / 100)
						UIManager:close(dialog)
						if touchmenu_instance then
							touchmenu_instance:updateItems()
						end
					end,
				},
			},
		},
	}
	UIManager:show(dialog)
	dialog:onShowKeyboard()
end

-- Popup font size dialog ------------------------------------------------------
-- Same SpinWidget-based picker (increment/decrement + confirm) used below for
-- "Popup border thickness", for visual/interaction consistency. Uses
-- SpinWidget's value_table/value_index mode (the same mechanism KOReader's
-- own menus use for picking among a fixed list of values) so only the sizes
-- in POPUP_FONT_SIZES are ever selectable, instead of a continuous range.
-- Applied to every dictionary popup (read fresh each time a popup is built
-- via getPopupFontSize, so the new value takes effect immediately on the
-- very next popup shown -- no restart needed) and persisted so it's
-- remembered across app restarts.
function FloatingDictionary:showPopupFontSizeDialog(touchmenu_instance)
	local current_size = self:getPopupFontSize()
	local current_index = 1
	for i, size in ipairs(POPUP_FONT_SIZES) do
		if size == current_size then
			current_index = i
			break
		end
	end

	UIManager:show(SpinWidget:new{
		title_text = _("Popup font size"),
		info_text = _("Font size for the word/definition text in every dictionary popup."),
		value_table = POPUP_FONT_SIZES,
		value_index = current_index,
		value_step = 1,
		value_hold_step = 2,
		ok_text = _("Set"),
		callback = function(spin)
			self:setPopupFontSize(spin.value)
			if touchmenu_instance then
				touchmenu_instance:updateItems()
			end
		end,
	})
end

-- Popup border dialogs -------------------------------------------------------
-- Same SpinWidget-based picker (increment/decrement + confirm) KOReader's
-- own "Gray highlight opacity" setting uses, reused here for consistency
-- with the rest of the KOReader UI. Applies to every dictionary popup card
-- (see getPopupBorderColor/getPopupBorderThickness, read fresh each time a
-- popup is built, so the new value takes effect immediately on the very
-- next popup shown -- no restart needed).
function FloatingDictionary:showPopupBorderThicknessDialog(touchmenu_instance)
	UIManager:show(SpinWidget:new{
		title_text = _("Popup border thickness"),
		info_text = T(
			_("Border thickness, in pixels, for every dictionary popup (%1-%2)."),
			POPUP_BORDER_THICKNESS_MIN, POPUP_BORDER_THICKNESS_MAX
		),
		value = self:getPopupBorderThickness(),
		value_min = POPUP_BORDER_THICKNESS_MIN,
		value_max = POPUP_BORDER_THICKNESS_MAX,
		value_step = 1,
		value_hold_step = 2,
		ok_text = _("Set"),
		callback = function(spin)
			self:setPopupBorderThickness(spin.value)
			if touchmenu_instance then
				touchmenu_instance:updateItems()
			end
		end,
	})
end

function FloatingDictionary:showPopupBorderDarknessDialog(touchmenu_instance)
	UIManager:show(SpinWidget:new{
		title_text = _("Popup border darkness"),
		info_text = _("Border darkness for every dictionary popup, from 0 (white/invisible) to 1 (solid black)."),
		value = self:getPopupBorderDarkness(),
		value_min = POPUP_BORDER_DARKNESS_MIN,
		value_max = POPUP_BORDER_DARKNESS_MAX,
		value_step = POPUP_BORDER_DARKNESS_STEP,
		value_hold_step = POPUP_BORDER_DARKNESS_STEP * 2,
		precision = "%.1f",
		ok_text = _("Set"),
		callback = function(spin)
			self:setPopupBorderDarkness(spin.value)
			if touchmenu_instance then
				touchmenu_instance:updateItems()
			end
		end,
	})
end

function FloatingDictionary:getVisibleActionsSetting()
	local saved = G_reader_settings:readSetting(SETTING_VISIBLE_ACTIONS)
	if type(saved) ~= "table" then
		saved = {}
	end
	return saved
end

function FloatingDictionary:isActionVisible(action_id)
	if action_id == ACTION_EXTERNAL then
		return self:isShowExternalButtonsEnabled()
	end
	if type(action_id) == "string" and action_id:sub(1, 4) == "ext:" then
		return self:isExternalButtonVisible(action_id:sub(5))
	end
	local saved = self:getVisibleActionsSetting()
	if saved[action_id] == nil then
		return true -- shown by default
	end
	return saved[action_id] and true or false
end

function FloatingDictionary:setActionVisible(action_id, visible)
	if action_id == ACTION_EXTERNAL then
		self:setShowExternalButtonsEnabled(visible)
		return
	end
	if type(action_id) == "string" and action_id:sub(1, 4) == "ext:" then
		return self:setExternalButtonVisible(action_id:sub(5), visible)
	end
	local saved = self:getVisibleActionsSetting()
	saved[action_id] = visible and true or false
	G_reader_settings:saveSetting(SETTING_VISIBLE_ACTIONS, saved)
end

-- Buttons registered by other plugins, exposed as dynamic footer actions so
-- they get the same order / show-hide / custom text / custom icon controls
-- as the built-in buttons. Discovered without a lookup context (no word), so
-- labels come from the spec's own text/text_func. Cached per instance; the
-- settings menus clear the cache when they open so newly installed plugins
-- are picked up.
function FloatingDictionary:getExternalActions()
	if self._ext_actions then
		return self._ext_actions
	end

	local list, by_id = {}, {}
	local ok, specs = pcall(function()
		return self:discoverExternalButtons(nil, nil, nil, 1, nil, nil, nil, true)
	end)
	if ok and type(specs) == "table" then
		for _, spec in ipairs(specs) do
			local key = self:getExternalButtonKey(spec)
			if key and not by_id["ext:" .. key] then
				local label = tostring(spec.menu_text or spec.text or key)
				local action = {
					id = "ext:" .. key,
					label = label,
					short_label = label,
					kind = "external_button",
					ext_key = key,
				}
				by_id[action.id] = action
				table.insert(list, action)
			end
		end
	end

	self._ext_actions_by_id = by_id
	-- Don't cache an empty result: plugins may still be registering.
	if #list > 0 then
		self._ext_actions = list
	end
	return list
end

-- Button Text for the small menu ONLY. Deliberately its own setting, separate
-- from the "Buttons shown in preview" custom labels, so renaming a button in
-- one place never changes the other.
function FloatingDictionary:getSmallMenuCustomLabel(action_id)
	local saved = G_reader_settings:readSetting("floatingdictionary_small_menu_custom_labels")
	local label = type(saved) == "table" and saved[action_id] or nil
	if type(label) ~= "string" then
		return nil
	end
	label = trim(label)
	if label == "" then
		return nil
	end
	return label
end

function FloatingDictionary:setSmallMenuCustomLabel(action_id, new_label)
	local saved = G_reader_settings:readSetting("floatingdictionary_small_menu_custom_labels")
	if type(saved) ~= "table" then
		saved = {}
	end
	local trimmed = trim(new_label)
	if trimmed == "" then
		saved[action_id] = nil
	else
		saved[action_id] = trimmed
	end
	G_reader_settings:saveSetting("floatingdictionary_small_menu_custom_labels", saved)
end

function FloatingDictionary:getActionById(action_id)
	local action = ACTION_BY_ID[action_id]
	if action then
		return action
	end
	if type(action_id) == "string" and action_id:sub(1, 4) == "ext:" then
		self:getExternalActions()
		return self._ext_actions_by_id and self._ext_actions_by_id[action_id] or nil
	end
	-- Small selection-menu actions (ids "sm_*") live in their own registry
	-- (SMALL_MENU_ACTION_BY_ID), separate from the footer's ACTION_BY_ID --
	-- see the comment above SMALL_MENU_ACTIONS. Without this branch, every
	-- caller that resolves a small-menu id through this same function
	-- (showFloatingActionMenuForSelection, genSmallMenuButtonsMenu, ...)
	-- always got nil back for "sm_*" ids, which made
	-- showFloatingActionMenuForSelection build zero actions and refuse to
	-- show the small menu at all, regardless of the user's settings.
	local small_menu_action = SMALL_MENU_ACTION_BY_ID[action_id]
	if small_menu_action then
		return small_menu_action
	end
	return nil
end

-- Persisted footer button order. Falls back to the default ACTIONS order,
-- and stays in sync with ACTIONS even if it changes between versions: any
-- id missing from the saved order is appended, and any id no longer in
-- ACTIONS (e.g. a removed action) is dropped.
function FloatingDictionary:getActionOrderSetting()
	local saved = G_reader_settings:readSetting(SETTING_ACTIONS_ORDER)
	if type(saved) ~= "table" then
		saved = {}
	end

	-- Buttons registered by other plugins are dynamic actions (id "ext:<key>")
	-- ordered together with the built-in ones. ACTION_EXTERNAL is only a
	-- position anchor now: where it sat (default: just before "Next result",
	-- or wherever an older saved order had it) is where newly discovered
	-- external buttons are inserted the first time.
	self:getExternalActions()
	local ext_by_id = self._ext_actions_by_id or {}

	local seen = {}
	local order = {}
	local ext_insert_pos
	for _, action_id in ipairs(saved) do
		if action_id == ACTION_EXTERNAL then
			ext_insert_pos = ext_insert_pos or (#order + 1)
		elseif (ACTION_BY_ID[action_id] or ext_by_id[action_id]) and not seen[action_id] then
			seen[action_id] = true
			table.insert(order, action_id)
		end
	end

	for _, action in ipairs(ACTIONS) do
		if action.id ~= ACTION_EXTERNAL and not seen[action.id] then
			seen[action.id] = true
			table.insert(order, action.id)
		end
	end

	local pos = ext_insert_pos
	if not pos then
		pos = #order + 1
		for i, id in ipairs(order) do
			if id == ACTION_NAV_NEXT then
				pos = i
				break
			end
		end
	end
	for _, action in ipairs(self._ext_actions or {}) do
		if not seen[action.id] then
			seen[action.id] = true
			table.insert(order, pos, action.id)
			pos = pos + 1
		end
	end

	return order
end

function FloatingDictionary:setActionOrderSetting(order)
	G_reader_settings:saveSetting(SETTING_ACTIONS_ORDER, order)
end

-- ACTIONS reordered per the persisted user order (all actions, regardless
-- of visibility; getVisibleActions filters that afterwards).
function FloatingDictionary:getOrderedActions()
	local order = self:getActionOrderSetting()
	local ordered = {}
	for _, action_id in ipairs(order) do
		local action = self:getActionById(action_id)
		if action then
			table.insert(ordered, action)
		end
	end
	return ordered
end

-- Swaps action_id with its neighbor in the given direction (-1 = up/earlier,
-- 1 = down/later) and persists the new order. No-op at either end of the list.
function FloatingDictionary:moveAction(action_id, direction)
	local order = self:getActionOrderSetting()

	local current_pos
	for pos, id in ipairs(order) do
		if id == action_id then
			current_pos = pos
			break
		end
	end
	if not current_pos then
		return
	end

	local target_pos = current_pos + direction
	if target_pos < 1 or target_pos > #order then
		return
	end

	order[current_pos], order[target_pos] = order[target_pos], order[current_pos]
	self:setActionOrderSetting(order)
end

-- Small selection menu buttons ------------------------------------------------
-- Which SMALL_MENU_ACTIONS entries the small "Highlight / Add Note" style
-- menu shows, and in what order -- capped at SMALL_MENU_MAX_BUTTONS (5).
-- Falls back to SMALL_MENU_DEFAULT_BUTTONS the first time (nothing saved yet)
-- and, same as getActionOrderSetting above, silently drops any id no longer
-- recognised and any id beyond the cap, so a saved setting can never produce
-- more buttons than the menu is allowed to show.
function FloatingDictionary:getSmallMenuButtonIds()
	local saved = G_reader_settings:readSetting(SETTING_SMALL_MENU_BUTTONS)
	local order = {}
	local seen = {}
	if type(saved) == "table" then
		for _, id in ipairs(saved) do
			if self:getActionById(id) and not seen[id] and #order < SMALL_MENU_MAX_BUTTONS then
				seen[id] = true
				table.insert(order, id)
			end
		end
	end

	if #order == 0 then
		for _, id in ipairs(SMALL_MENU_DEFAULT_BUTTONS) do
			if #order >= SMALL_MENU_MAX_BUTTONS then
				break
			end
			if self:getActionById(id) and not seen[id] then
				seen[id] = true
				table.insert(order, id)
			end
		end
	end

	-- Hard cap: never return more than SMALL_MENU_MAX_BUTTONS, regardless of
	-- what's saved or how many sources contribute.
	while #order > SMALL_MENU_MAX_BUTTONS do
		table.remove(order)
	end

	return order
end

function FloatingDictionary:setSmallMenuButtonIds(order)
	G_reader_settings:saveSetting(SETTING_SMALL_MENU_BUTTONS, order)
end

function FloatingDictionary:isSmallMenuButtonEnabled(action_id)
	for _, id in ipairs(self:getSmallMenuButtonIds()) do
		if id == action_id then
			return true
		end
	end
	return false
end

-- Enables/disables one action, appending newly-enabled ones to the end of
-- the current order. Refuses to enable a button beyond SMALL_MENU_MAX_BUTTONS
-- (returns false plus a user-facing message) rather than silently dropping
-- one of the existing ones -- the user must free up a slot first.
function FloatingDictionary:toggleSmallMenuButton(action_id)
	local order = self:getSmallMenuButtonIds()

	for pos, id in ipairs(order) do
		if id == action_id then
			table.remove(order, pos)
			self:setSmallMenuButtonIds(order)
			return true
		end
	end

	if #order >= SMALL_MENU_MAX_BUTTONS then
		return false, T(_("Maximum of %1 buttons. Remove one first."), SMALL_MENU_MAX_BUTTONS)
	end

	table.insert(order, action_id)
	self:setSmallMenuButtonIds(order)
	return true
end

function FloatingDictionary:moveSmallMenuButton(action_id, direction)
	local order = self:getSmallMenuButtonIds()

	local current_pos
	for pos, id in ipairs(order) do
		if id == action_id then
			current_pos = pos
			break
		end
	end
	if not current_pos then
		return
	end

	local target_pos = current_pos + direction
	if target_pos < 1 or target_pos > #order then
		return
	end

	order[current_pos], order[target_pos] = order[target_pos], order[current_pos]
	self:setSmallMenuButtonIds(order)
end

-- Settings submenu for the small selection menu: a checkbox row per
-- candidate action (toggle show/hide, capped at SMALL_MENU_MAX_BUTTONS) plus,
-- for every currently-enabled one, a small "Move up / Move down / Remove"
-- submenu to set its order -- mirrors the existing "Buttons shown in preview"
-- UX (genVisibleActionsMenu) but simplified, since there's no icon config and
-- no unlimited footer to manage here, only up to 5 plain-text buttons.
--
-- Candidate list is built by combining THREE sources (see issue #7/#8):
--   1. The plain text buttons from ACTIONS (no `kind`) -- the exact same
--      entries "Buttons shown in preview" governs, reusing their ids.
--   2. The small menu's own SMALL_MENU_ACTIONS (Add Note), which has no
--      footer equivalent. It is listed together with the text buttons
--      (no separate heading of its own).
--   3. Every button registered by other dictionary plugins, via the exact
--      same source "Other plugins" (getExternalActions) already uses --
--      no second parallel detection path.
-- Candidates are labelled by source so the user can tell at a glance which
-- is which, and no id is ever listed twice even if it appears in more than
-- one source (deduplication is by id).
function FloatingDictionary:genSmallMenuButtonsMenu()
	local items = {}

	table.insert(items, {
		text = T(_("Choose up to %1 buttons for the small selection menu, and set their order."), SMALL_MENU_MAX_BUTTONS),
		enabled = false,
		separator = true,
	})

	-- Built every time the menu is shown, so newly installed plugin buttons
	-- or changed visibility are picked up without a restart.
	local function build_candidates()
		local candidates = {}
		local seen = {}

		for __, action in ipairs(ACTIONS) do
			if not action.kind and not seen[action.id] then
				seen[action.id] = true
				table.insert(candidates, {
					id = action.id, label = action.label, source = _("Text buttons"),
				})
			end
		end

		for __, action in ipairs(SMALL_MENU_ACTIONS) do
			if not seen[action.id] then
				seen[action.id] = true
				table.insert(candidates, {
					id = action.id, label = action.label, source = _("Text buttons"),
				})
			end
		end

		self:getExternalActions()
		for __, action in ipairs(self._ext_actions or {}) do
			if not seen[action.id] then
				seen[action.id] = true
				table.insert(candidates, {
					id = action.id, label = action.label, source = _("Other plugins"),
					external = true,
				})
			end
		end

		return candidates
	end

	local enabled_order = self:getSmallMenuButtonIds()
	for pos, action_id in ipairs(enabled_order) do
		local action = self:getActionById(action_id)
		table.insert(items, {
			text_func = function()
				return T("%1. %2", pos, action and action.label or action_id)
			end,
			keep_menu_open = true,
			sub_item_table_func = function()
				local current_order = self:getSmallMenuButtonIds()
				local current_pos
				for p, id in ipairs(current_order) do
					if id == action_id then
						current_pos = p
						break
					end
				end
				return {
					{
						text = _("Move up"),
						enabled_func = function()
							return current_pos and current_pos > 1
						end,
						keep_menu_open = true,
						callback = function(touchmenu_instance)
							self:moveSmallMenuButton(action_id, -1)
							if touchmenu_instance then
								touchmenu_instance.item_table = self:genSmallMenuButtonsMenu()
								touchmenu_instance:updateItems()
							end
						end,
					},
					{
						text = _("Move down"),
						enabled_func = function()
							return current_pos and current_pos < #current_order
						end,
						keep_menu_open = true,
						callback = function(touchmenu_instance)
							self:moveSmallMenuButton(action_id, 1)
							if touchmenu_instance then
								touchmenu_instance.item_table = self:genSmallMenuButtonsMenu()
								touchmenu_instance:updateItems()
							end
						end,
					},
					{
						text = _("Remove from small menu"),
						keep_menu_open = true,
						callback = function(touchmenu_instance)
							self:toggleSmallMenuButton(action_id)
							if touchmenu_instance then
								touchmenu_instance.item_table = self:genSmallMenuButtonsMenu()
								touchmenu_instance:updateItems()
							end
						end,
					},
				}
			end,
		})
	end

	table.insert(items, {
		text = _("Available buttons"),
		enabled = false,
		separator = true,
	})

	local current_source = nil
	for __, candidate in ipairs(build_candidates()) do
		-- Only "Other plugins" gets a heading; the plain text buttons are
		-- listed directly, without any title of their own.
		if candidate.source ~= current_source then
			current_source = candidate.source
			if candidate.external then
				table.insert(items, {
					text = candidate.source,
					enabled = false,
				})
			end
		end
		table.insert(items, {
			text = candidate.label,
			checked_func = function()
				return self:isSmallMenuButtonEnabled(candidate.id)
			end,
			keep_menu_open = true,
			callback = function(touchmenu_instance)
				local ok, err = self:toggleSmallMenuButton(candidate.id)
				if not ok and err then
					self:notify(err)
				end
				if touchmenu_instance then
					touchmenu_instance.item_table = self:genSmallMenuButtonsMenu()
					touchmenu_instance:updateItems()
				end
			end,
		})

		-- Every button coming from another plugin gets its own Button Text
		-- right under it: the text rendered on that button in the small menu
		-- (and wherever else the button shows a text label). Purely visual --
		-- the button's id/key and the action it runs are never touched.
		if candidate.external then
			table.insert(items, {
				text_func = function()
					local custom = self:getSmallMenuCustomLabel(candidate.id)
					return T(_("    Button Text: %1"), custom or candidate.label)
				end,
				keep_menu_open = true,
				callback = function(touchmenu_instance)
					self:showActionCustomLabelDialog(candidate.id, touchmenu_instance, self.genSmallMenuButtonsMenu, {
						description = _("Text shown on this button. Leave blank to use the plugin's own name."),
						input_hint = candidate.label,
						get = function(id) return self:getSmallMenuCustomLabel(id) end,
						set = function(id, text) self:setSmallMenuCustomLabel(id, text) end,
					})
				end,
			})
		end
	end

	return items
end

-- "Other plugins" submenu -----------------------------------------------------
-- Buttons registered by other installed dictionary plugins (e.g. Wikipedia,
-- Assistant), listed by name with a master on/off switch above them. Styled
-- like "Small menu buttons" above: each entry shows its position and current
-- shown/hidden state, and tapping it opens a small sub-menu with Move up /
-- Move down / Show-Hide. Reuses the same moveAction / isActionVisible /
-- setActionVisible plumbing as the main "Buttons shown in preview" menu, just
-- filtered down to only the "ext:" (other-plugin) action ids.
function FloatingDictionary:genOtherPluginsMenu()
	local items = {}

	table.insert(items, {
		text = _("Show buttons from other plugins"),
		checked_func = function()
			return self:isShowExternalButtonsEnabled()
		end,
		callback = function()
			self:setShowExternalButtonsEnabled(not self:isShowExternalButtonsEnabled())
		end,
		separator = true,
	})

	self:getExternalActions()
	local orderable = {}
	for _, action in ipairs(self:getOrderedActions()) do
		if type(action.id) == "string" and action.id:sub(1, 4) == "ext:" then
			table.insert(orderable, action)
		end
	end

	if #orderable == 0 then
		table.insert(items, {
			text = _("No other dictionary plugins detected."),
			enabled = false,
		})
		return items
	end

	self._other_plugin_selected = self._other_plugin_selected or orderable[1].id
	local selected_still_present = false
	for _, action in ipairs(orderable) do
		if action.id == self._other_plugin_selected then
			selected_still_present = true
			break
		end
	end
	if not selected_still_present then
		self._other_plugin_selected = orderable[1].id
	end

	local function refresh(touchmenu_instance)
		if not touchmenu_instance then
			return
		end
		touchmenu_instance.item_table = self:genOtherPluginsMenu()
		touchmenu_instance:updateItems()
	end

	table.insert(items, {
		text = _("Tap a plugin to select it, then use \"Move up\" / \"Move down\" to set its position. Use the checkbox row to show/hide it."),
		enabled = false,
		separator = true,
	})

	table.insert(items, {
		text_func = function()
			local action = self:getActionById(self._other_plugin_selected)
			return T(_("Move up: %1"), action and action.label or self._other_plugin_selected)
		end,
		keep_menu_open = true,
		callback = function(touchmenu_instance)
			self:moveAction(self._other_plugin_selected, -1)
			refresh(touchmenu_instance)
		end,
	})
	table.insert(items, {
		text_func = function()
			local action = self:getActionById(self._other_plugin_selected)
			return T(_("Move down: %1"), action and action.label or self._other_plugin_selected)
		end,
		keep_menu_open = true,
		callback = function(touchmenu_instance)
			self:moveAction(self._other_plugin_selected, 1)
			refresh(touchmenu_instance)
		end,
	})
	table.insert(items, {
		text_func = function()
			local action = self:getActionById(self._other_plugin_selected)
			local visible = self:isActionVisible(self._other_plugin_selected)
			return T(visible and _("Hide: %1") or _("Show: %1"), action and action.label or self._other_plugin_selected)
		end,
		keep_menu_open = true,
		callback = function(touchmenu_instance)
			self:setActionVisible(self._other_plugin_selected, not self:isActionVisible(self._other_plugin_selected))
			refresh(touchmenu_instance)
		end,
	})
	table.insert(items, {
		text_func = function()
			local action = self:getActionById(self._other_plugin_selected)
			local custom = self:getActionCustomLabel(self._other_plugin_selected)
			local current = custom or (action and getButtonInitial(action.short_label or action.label)) or "?"
			return T(_("Button text: %1 (currently \"%2\")"),
				action and action.label or self._other_plugin_selected, current)
		end,
		keep_menu_open = true,
		callback = function(touchmenu_instance)
			self:showActionCustomLabelDialog(self._other_plugin_selected, touchmenu_instance, self.genOtherPluginsMenu)
		end,
	})
	table.insert(items, {
		text_func = function()
			local action = self:getActionById(self._other_plugin_selected)
			local icon_path = self:getActionCustomIcon(self._other_plugin_selected)
			local current = icon_path and icon_path:match("([^/]+)$") or _("none, using text")
			return T(_("Button icon: %1 (currently: %2)"),
				action and action.label or self._other_plugin_selected, current)
		end,
		separator = true,
		keep_menu_open = true,
		sub_item_table_func = function()
			return self:genActionCustomIconMenu(self._other_plugin_selected)
		end,
	})

	for pos, action in ipairs(orderable) do
		local action_id = action.id
		table.insert(items, {
			text_func = function()
				local visibility = self:isActionVisible(action_id) and _("shown") or _("hidden")
				return T("%1. %2 (%3)", pos, action.label, visibility)
			end,
			radio = true,
			checked_func = function()
				return self._other_plugin_selected == action_id
			end,
			keep_menu_open = true,
			callback = function(touchmenu_instance)
				self._other_plugin_selected = action_id
				refresh(touchmenu_instance)
			end,
		})
	end

	return items
end

-- Custom footer button labels ------------------------------------------------
-- Lets the user replace the single-letter fallback text of a footer button
-- (e.g. "H" for Highlight) with their own short text of choice. Purely
-- cosmetic: it only changes what getActionIconSpec renders as the button's
-- text-fallback label, never the action itself, its icon (when a plugin
-- icon file is present, that still wins over any text label, exactly as
-- before), its visibility, or its order. Stored as {action_id -> string},
-- trimmed on save; an empty/whitespace-only value is treated as "not set"
-- so the button reverts to the default initial letter, matching the
-- "leave blank or reset to restore default" behavior asked for.
function FloatingDictionary:getActionCustomLabelsSetting()
	local saved = G_reader_settings:readSetting(SETTING_ACTION_CUSTOM_LABELS)
	if type(saved) ~= "table" then
		saved = {}
	end
	return saved
end

-- Returns the user's custom label for action_id, or nil if none is set (in
-- which case callers should fall back to the default initial letter).
function FloatingDictionary:getActionCustomLabel(action_id)
	local saved = self:getActionCustomLabelsSetting()
	local label = saved[action_id]
	if type(label) ~= "string" then
		return nil
	end
	label = trim(label)
	if label == "" then
		return nil
	end
	return label
end

-- Saves (or clears, when new_label is empty/nil) the custom label for
-- action_id.
function FloatingDictionary:setActionCustomLabel(action_id, new_label)
	local saved = self:getActionCustomLabelsSetting()
	local trimmed = trim(new_label)
	if trimmed == "" then
		saved[action_id] = nil
	else
		saved[action_id] = trimmed
	end
	G_reader_settings:saveSetting(SETTING_ACTION_CUSTOM_LABELS, saved)
end

-- The text actually shown on a text-fallback footer button: the user's
-- custom label when set, otherwise the default single-letter initial.
function FloatingDictionary:getActionButtonLabel(action)
	if not action then
		return "?"
	end
	local custom = self:getActionCustomLabel(action.id)
	if custom then
		return custom
	end
	return getButtonInitial(action.short_label or action.label)
end

-- Custom footer button SVG icons ---------------------------------------------
-- Lets the user pick a .svg file from floatingdictionary-images/ (a folder
-- living directly inside the plugin's own install directory, alongside
-- main.lua) to use as a button's icon instead of a text label. Selecting an
-- icon does not erase any custom text the user previously typed for that
-- button (see showActionCustomLabelDialog) -- it simply takes priority over
-- it while set (getActionIconSpec below), exactly the same relationship the
-- plugin's own bundled icons/ already had with text labels. Clearing the
-- icon (via "None (use text)") reveals that text label again unchanged.
function FloatingDictionary:getCustomIconsDir()
	if not self.path or self.path == "" then
		return nil
	end
	return self.path .. "/" .. CUSTOM_ICONS_DIR_NAME
end

-- Scans floatingdictionary-images/ for .svg files and returns their plain
-- filenames (no path, no extension needed by the user), sorted
-- alphabetically, so the picker menu below never requires typing a
-- filename or path by hand. Missing/unreadable directory simply yields an
-- empty list rather than erroring.
function FloatingDictionary:getAvailableCustomIcons()
	local dir = self:getCustomIconsDir()
	local names = {}
	if not dir then
		return names
	end

	local ok, iter, dir_obj = pcall(lfs.dir, dir)
	if not ok then
		return names
	end

	for entry in iter, dir_obj do
		if entry ~= "." and entry ~= ".." then
			local fullpath = dir .. "/" .. entry
			local attr = lfs.attributes(fullpath)
			if attr and attr.mode == "file" and entry:lower():match("%.svg$") then
				table.insert(names, entry)
			end
		end
	end

	table.sort(names, function(a, b)
		return a:lower() < b:lower()
	end)
	return names
end

function FloatingDictionary:getActionCustomIconsSetting()
	local saved = G_reader_settings:readSetting(SETTING_ACTION_CUSTOM_ICONS)
	if type(saved) ~= "table" then
		saved = {}
	end
	return saved
end

-- Returns the full path to action_id's chosen icon file, or nil if none is
-- set *or* the previously chosen file no longer exists on disk -- the
-- caller (getActionIconSpec) treats both cases identically, which is what
-- gives the "deleted file -> automatically falls back" behavior asked for.
-- Deliberately does not delete the now-dangling setting entry here: if the
-- file reappears later (e.g. restored from a backup), the plugin picks it
-- back up automatically with no extra step from the user.
function FloatingDictionary:getActionCustomIcon(action_id)
	local saved = self:getActionCustomIconsSetting()
	local filename = saved[action_id]
	if type(filename) ~= "string" or filename == "" then
		return nil
	end

	local dir = self:getCustomIconsDir()
	if not dir then
		return nil
	end

	local fullpath = dir .. "/" .. filename
	if not fileExists(fullpath) then
		return nil
	end
	return fullpath
end

-- Saves (or clears, when filename is empty/nil) the chosen icon filename
-- for action_id. Only the bare filename is stored (never a full path), so
-- the plugin can be moved/reinstalled to a different directory without
-- breaking the setting.
function FloatingDictionary:setActionCustomIcon(action_id, filename)
	local saved = self:getActionCustomIconsSetting()
	if type(filename) == "string" and filename ~= "" then
		saved[action_id] = filename
	else
		saved[action_id] = nil
	end
	G_reader_settings:saveSetting(SETTING_ACTION_CUSTOM_ICONS, saved)
end

-- Dictionary display order -------------------------------------------------
-- User-ranked list of installed dictionaries (see SETTING_DICTIONARY_ORDER
-- above for the full rationale). Any dictionary present on disk but missing
-- from the saved order is appended at the end (alphabetically, keeping
-- getInstalledDictionaryNames's own sort), and any name in the saved order
-- that no longer corresponds to an installed dictionary (uninstalled since)
-- is silently dropped -- exactly the same "stays in sync automatically"
-- behavior already used for the footer-button order.
function FloatingDictionary:getDictionaryOrderSetting()
	local installed = self:getInstalledDictionaryNames()
	local installed_set = {}
	for _, name in ipairs(installed) do
		installed_set[name] = true
	end

	local saved = G_reader_settings:readSetting(SETTING_DICTIONARY_ORDER)
	if type(saved) ~= "table" then
		saved = {}
	end

	local seen = {}
	local order = {}
	for _, name in ipairs(saved) do
		if installed_set[name] and not seen[name] then
			seen[name] = true
			table.insert(order, name)
		end
	end

	for _, name in ipairs(installed) do
		if not seen[name] then
			seen[name] = true
			table.insert(order, name)
		end
	end

	return order
end

function FloatingDictionary:setDictionaryOrderSetting(order)
	G_reader_settings:saveSetting(SETTING_DICTIONARY_ORDER, order)
end

-- Swaps dict_name with its neighbor in the given direction (-1 = up/earlier,
-- 1 = down/later) and persists the new order. No-op at either end, or if
-- dict_name isn't currently in the (synced) order for any reason.
function FloatingDictionary:moveDictionaryInOrder(dict_name, direction)
	local order = self:getDictionaryOrderSetting()

	local current_pos
	for pos, name in ipairs(order) do
		if name == dict_name then
			current_pos = pos
			break
		end
	end
	if not current_pos then
		return
	end

	local target_pos = current_pos + direction
	if target_pos < 1 or target_pos > #order then
		return
	end

	order[current_pos], order[target_pos] = order[target_pos], order[current_pos]
	self:setDictionaryOrderSetting(order)
end

-- Returns { [dict_name] = rank_number, ... } for O(1) lookups when sorting
-- lookup results (sortResultsByDictionaryOrder below), rank 1 = shown first.
-- Kept separate from getDictionaryOrderSetting so callers that just need to
-- test membership/position don't all re-walk the ordered array themselves.
function FloatingDictionary:getDictionaryRankMap()
	local order = self:getDictionaryOrderSetting()
	local ranks = {}
	for pos, name in ipairs(order) do
		ranks[name] = pos
	end
	return ranks
end

-- Submenu (plain native KOReader Menu items, same family of widgets as
-- genVisibleActionsMenu above -- no custom widget code)
-- opened from the "Dictionary order" entry: one row per installed
-- dictionary, showing its current rank ("1.", "2.", ...) and its name, plus
-- a "Move up" / "Move down" pair of rows right underneath acting on
-- whichever dictionary the user tapped last.
function FloatingDictionary:genDictionaryOrderMenu()
	local order = self:getDictionaryOrderSetting()

	if #order == 0 then
		return {
			{
				text = _("No dictionaries found. Install or enable a dictionary first."),
				enabled = false,
			},
		}
	end

	self._dict_order_selected = self._dict_order_selected or order[1]

	local selected_still_installed = false
	for _, name in ipairs(order) do
		if name == self._dict_order_selected then
			selected_still_installed = true
			break
		end
	end
	if not selected_still_installed then
		self._dict_order_selected = order[1]
	end

	local function refresh(touchmenu_instance)
		if not touchmenu_instance then
			return
		end
		touchmenu_instance.item_table = self:genDictionaryOrderMenu()
		touchmenu_instance:updateItems()
	end

	local items = {}

	table.insert(items, {
		text = _("Tap a dictionary to select it, then use \"Move up\" / \"Move down\" below to set its priority. Dictionaries higher on this list appear first when you look up a word."),
		enabled = false,
		separator = true,
	})

	table.insert(items, {
		text_func = function()
			return T(_("Move up: %1"), self._dict_order_selected)
		end,
		keep_menu_open = true,
		callback = function(touchmenu_instance)
			self:moveDictionaryInOrder(self._dict_order_selected, -1)
			refresh(touchmenu_instance)
		end,
	})
	table.insert(items, {
		text_func = function()
			return T(_("Move down: %1"), self._dict_order_selected)
		end,
		keep_menu_open = true,
		separator = true,
		callback = function(touchmenu_instance)
			self:moveDictionaryInOrder(self._dict_order_selected, 1)
			refresh(touchmenu_instance)
		end,
	})

	for pos, dict_name in ipairs(order) do
		table.insert(items, {
			text_func = function()
				return T("%1. %2", pos, dict_name)
			end,
			radio = true,
			checked_func = function()
				return self._dict_order_selected == dict_name
			end,
			keep_menu_open = true,
			callback = function(touchmenu_instance)
				self._dict_order_selected = dict_name
				refresh(touchmenu_instance)
			end,
		})
	end

	return items
end

function FloatingDictionary:isShowExternalButtonsEnabled()
	return G_reader_settings:nilOrTrue(SETTING_SHOW_EXTERNAL_BUTTONS)
end

function FloatingDictionary:setShowExternalButtonsEnabled(enabled)
	G_reader_settings:saveSetting(SETTING_SHOW_EXTERNAL_BUTTONS, enabled and true or false)
end

-- Per-button visibility for buttons harvested from other plugins. Setting
-- key is inline (not a top-level local) because main.lua is at LuaJIT's
-- 200-locals limit. Explicit user choice always wins; with no choice saved,
-- every button is shown except the extra Assistant buttons (Wikipedia (AI),
-- Term X-Ray (AI), custom prompts): only Dictionary (AI) is on by default.
function FloatingDictionary:isAssistantButtonId(id)
	return type(id) == "string" and id:sub(1, 10) == "assistant_"
end

function FloatingDictionary:getExternalButtonKey(spec)
	if type(spec) ~= "table" then
		return nil
	end
	return spec.id or (spec.text and ("text:" .. tostring(spec.text))) or nil
end

function FloatingDictionary:isExternalButtonVisible(key)
	if not key then
		return true
	end
	local saved = G_reader_settings:readSetting("floatingdictionary_external_buttons_visibility")
	if type(saved) == "table" and type(saved[key]) == "boolean" then
		return saved[key]
	end
	return not (self:isAssistantButtonId(key) and key ~= "assistant_dictionary")
end

function FloatingDictionary:setExternalButtonVisible(key, visible)
	local saved = G_reader_settings:readSetting("floatingdictionary_external_buttons_visibility")
	if type(saved) ~= "table" then
		saved = {}
	end
	saved[key] = visible and true or false
	G_reader_settings:saveSetting("floatingdictionary_external_buttons_visibility", saved)
end

-- Assistant needs the selected text to build the book context, so the
-- selection/highlight can't be cleared when its button is tapped. Instead,
-- clear it when Assistant's answer window (assistant_viewer) is closed.
-- The class is wrapped once; the owner and dict_self are refreshed on every
-- arm so a reloaded plugin instance always takes over.
function FloatingDictionary:armAssistantHighlightCleanup(dict_self)
	local ok, Viewer = pcall(require, "assistant_viewer")
	if not ok or type(Viewer) ~= "table" or type(Viewer.onCloseWidget) ~= "function" then
		return
	end

	self.assistant_cleanup_pending = true
	self.assistant_cleanup_dict_self = dict_self
	Viewer._floatingdictionary_owner = self

	if Viewer._floatingdictionary_close_patched then
		return
	end
	Viewer._floatingdictionary_close_patched = true

	local original_onCloseWidget = Viewer.onCloseWidget
	Viewer.onCloseWidget = function(viewer, ...)
		local result = original_onCloseWidget(viewer, ...)
		local owner = Viewer._floatingdictionary_owner
		if owner and owner.assistant_cleanup_pending then
			owner.assistant_cleanup_pending = false
			local pending_dict_self = owner.assistant_cleanup_dict_self
			owner.assistant_cleanup_dict_self = nil
			owner.selection_snapshot = nil
			pcall(function()
				owner:clearOriginalHighlight(pending_dict_self)
				owner:clearSelection()
			end)
		end
		return result
	end
end

-- Runs a button from another plugin, tapped in the dictionary card. Closes
-- the small menu (and any dictionary cards) immediately, runs the plugin's
-- own callback unchanged, and makes sure the original word's highlight is
-- removed once that plugin's window is closed again.
function FloatingDictionary:runExternalButtonCallback(dict_self, candidate)
	-- Widgets already on screen: whatever appears after the callback and is
	-- not in this set belongs to the external plugin.
	local before = {}
	for _, entry in ipairs(UIManager._window_stack or {}) do
		if entry.widget then
			before[entry.widget] = true
		end
	end

	-- Small menu (and the dictionary cards) vanish right away.
	self:closeAllCards(false)

	local is_assistant = self:isAssistantButtonId(candidate.id)
	if is_assistant then
		self:armAssistantHighlightCleanup(dict_self)
	end

	local ok, err = pcall(candidate.callback)
	if not ok then
		logger.warn("FloatingDictionary: external dict button failed:", err)
	end

	if not is_assistant then
		self:armExternalHighlightCleanup(dict_self, before)
	end
	return true
end

-- Clears the selection/highlight of the original word once the window the
-- external plugin opened is closed. If no new window shows up (the plugin
-- did something without one), clears it after a short wait instead.
function FloatingDictionary:armExternalHighlightCleanup(dict_self, before)
	local owner = self
	local function finish()
		owner.selection_snapshot = nil
		pcall(function()
			owner:clearOriginalHighlight(dict_self)
			owner:clearSelection()
		end)
	end

	local attempts = 0
	local function poll()
		attempts = attempts + 1
		local new_widgets = {}
		for _, entry in ipairs(UIManager._window_stack or {}) do
			local widget = entry.widget
			if widget and not before[widget] and not widget._floatingdictionary_watch then
				table.insert(new_widgets, widget)
			end
		end

		if #new_widgets > 0 then
			local pending = #new_widgets
			for _, widget in ipairs(new_widgets) do
				widget._floatingdictionary_watch = true
				local original_close = widget.onCloseWidget
				widget.onCloseWidget = function(w, ...)
					local result
					if original_close then
						result = original_close(w, ...)
					end
					pending = pending - 1
					if pending == 0 then
						finish()
					end
					return result
				end
			end
			return
		end

		if attempts < 8 then
			UIManager:scheduleIn(0.25, poll)
		else
			finish()
		end
	end
	UIManager:scheduleIn(0.2, poll)
end

-- Default OFF, unlike most of this plugin's other toggles (which default
-- to nilOrTrue/on): Smart Highlight changes what a 2+ word selection *does*
-- (silently highlights instead of offering a dictionary lookup / the
-- Highlight-Add Note card), so an opt-in default keeps existing users'
-- current behavior unchanged until they deliberately turn it on.
function FloatingDictionary:isSmartHighlightEnabled()
	return G_reader_settings:isTrue(SETTING_SMART_HIGHLIGHT_ENABLED)
end

function FloatingDictionary:setSmartHighlightEnabled(enabled)
	G_reader_settings:saveSetting(SETTING_SMART_HIGHLIGHT_ENABLED, enabled and true or false)
end

-- Master on/off switch for the small menu (FloatingActionMenu), independent
-- from isPreviewEnabled (the floating dictionary card's own switch). See
-- SETTING_SMALL_MENU_ENABLED above.
function FloatingDictionary:isSmallMenuEnabled()
	return G_reader_settings:nilOrTrue(SETTING_SMALL_MENU_ENABLED)
end

function FloatingDictionary:setSmallMenuEnabled(enabled)
	G_reader_settings:saveSetting(SETTING_SMALL_MENU_ENABLED, enabled and true or false)
end

-- Direct integration with KOReader's built-in Vocabulary Builder plugin
-- (plugins/vocabbuilder.koplugin -- registers itself on the reader as
-- self.ui.vocabulary_builder, see that plugin's own main.lua:
-- `WidgetContainer:extend{ name = "vocabulary_builder", ... }`). This
-- plugin has shipped as part of KOReader itself since October 2022, so on
-- any reasonably current KOReader it is NOT something the user installs
-- separately -- it's present whenever they have it switched on in Tools ->
-- Plugin management, exactly as described in github issue #10.
--
-- BUG FIX (issue #10): this integration previously tried to reach a
-- *different*, third-party plugin instead -- require("widget/
-- vocabularyrepository"), which is the module path used by
-- nbngoc93/vocabulary.koplugin, not the one bundled with KOReader. For
-- anyone using the built-in plugin (almost everyone, since it's on by
-- default) that require silently never resolved, so "Save destination:
-- Vocabulary Builder" stayed permanently greyed out no matter what was
-- actually installed. A one-time failed require was also being cached
-- forever (vocabrepo_shared.tried), so even fixing detection later would
-- still have needed KOReader restarted at exactly the right moment to
-- pick it up.
--
-- The correct, supported integration point -- confirmed straight from that
-- plugin's own source (vocab_main.lua) -- is the same one KOReader's own
-- dictionary popup uses for its native "Add to vocabulary builder" button:
-- fire a "WordLookedUp" event and let VocabBuilder:onWordLookedUp do the
-- (correct, schema-aware) save itself. That also means this plugin no
-- longer needs to know anything about Vocabulary Builder's database schema
-- (word/book_title/prev_context/next_context/highlight) -- it just asks,
-- the same way the stock button does.
function FloatingDictionary:hasVocabBuilder()
	return (self.ui and self.ui.vocabulary_builder) ~= nil
end

-- Best-effort mirror of one saved word into Vocabulary Builder, so it shows
-- up in that plugin's "Learning" screen exactly as if the user had tapped
-- its own "Add to vocabulary builder" button. Always non-fatal: any
-- failure here (plugin off, event handler error, ...) is swallowed and
-- logged, never surfaces as an error to the user, and never blocks the
-- Word Review save this is called alongside.
--
-- is_manual is passed as true (the third "WordLookedUp" argument) so the
-- word saves regardless of Vocabulary Builder's own "auto-add every
-- lookup" setting -- see that plugin's onWordLookedUp: without is_manual,
-- it silently no-ops whenever its auto-add setting is off, which would
-- make this plugin's own explicit "Save for review" button appear to do
-- nothing.
--
-- Deliberately does not pass a definition/context of its own: Vocabulary
-- Builder captures prev/next context straight from the live selection on
-- self.ui.highlight when it handles the event, the same as it would for
-- its own button -- addSelectionToWordReview (the only caller) is careful
-- not to have cleared that selection yet, so this arrives while it's still
-- live.
function FloatingDictionary:mirrorWordToVocabBuilder(word)
	if not self:hasVocabBuilder() then
		return false
	end

	local book_title = (self.ui.doc_props and self.ui.doc_props.display_title) or _("Dictionary lookup")

	local ok, err = pcall(function()
		self.ui:handleEvent(Event:new("WordLookedUp", word, book_title, true)) -- is_manual: true
	end)
	if not ok then
		logger.warn("FloatingDictionary: mirroring word to vocabulary builder failed:", err)
		return false
	end

	return true
end

-- Where a "Save for review" action stores the word: this plugin's own Word
-- Review history, the Vocabulary Builder plugin's database, or both.
-- Configurable ONLY through the settings menu (see WordReview:genMenu in
-- wordreview.lua) -- never asked interactively at save time -- so tapping
-- "Save for review" always stays a single, uninterrupted action.
--
-- Defaults to "both", matching this plugin's original (pre-setting)
-- behavior, so upgrading users see no change until they deliberately pick
-- something else.
local SETTING_SAVE_DESTINATION = "floatingdictionary_save_destination"
local SAVE_DESTINATION_WORD_REVIEW = "word_review"
local SAVE_DESTINATION_VOCAB_BUILDER = "vocab_builder"
local SAVE_DESTINATION_BOTH = "both"

local VALID_SAVE_DESTINATIONS = {
	[SAVE_DESTINATION_WORD_REVIEW] = true,
	[SAVE_DESTINATION_VOCAB_BUILDER] = true,
	[SAVE_DESTINATION_BOTH] = true,
}

-- Returns the currently configured destination. Falls back to Word Review
-- when the saved choice is "vocab_builder" but that plugin is no longer
-- installed (e.g. removed after the setting was picked), so a save never
-- silently goes nowhere.
function FloatingDictionary:getSaveDestination()
	local saved = G_reader_settings:readSetting(SETTING_SAVE_DESTINATION)
	if type(saved) == "string" and VALID_SAVE_DESTINATIONS[saved] then
		if saved == SAVE_DESTINATION_VOCAB_BUILDER and not self:hasVocabBuilder() then
			return SAVE_DESTINATION_WORD_REVIEW
		end
		return saved
	end
	return SAVE_DESTINATION_BOTH
end

function FloatingDictionary:setSaveDestination(destination)
	if not VALID_SAVE_DESTINATIONS[destination] then
		destination = SAVE_DESTINATION_BOTH
	end
	G_reader_settings:saveSetting(SETTING_SAVE_DESTINATION, destination)
end

-- Ordered list of actions that should currently render as footer buttons.
-- Driven solely by the user's individually configured visibility/order
-- (the previous Display mode overrides have been removed entirely):
--   * A text button hidden via isActionVisible() is never inserted here, so
--     it never reaches makeButtons() and is never rendered (not dimmed,
--     not grayed, not a placeholder -- simply absent).
--   * External buttons always follow both the group switch and their own
--     per-button visibility.
function FloatingDictionary:getVisibleActions()
	local visible = {}
	for _, action in ipairs(self:getOrderedActions()) do
		if action.kind == "external_button" then
			if self:isShowExternalButtonsEnabled() and self:isActionVisible(action.id) then
				table.insert(visible, action)
			end
		else
			-- "Buttons shown in preview" (Shown/Hidden) is the single source
			-- of truth for which buttons render in the floating dictionary
			-- footer: a Hidden button is never inserted here, so it never
			-- reaches makeButtons() and is never rendered (not dimmed,
			-- not grayed, not a placeholder -- simply absent).
			if self:isActionVisible(action.id) then
				table.insert(visible, action)
			end
		end
	end
	return visible
end

function FloatingDictionary:getPluginIconFile(action_id)
	self.plugin_icon_cache = self.plugin_icon_cache or {}
	if self.plugin_icon_cache[action_id] ~= nil then
		return self.plugin_icon_cache[action_id] or nil
	end

	local candidates = PLUGIN_ICON_CANDIDATES[action_id]
	if not candidates or not self.path or self.path == "" then
		self.plugin_icon_cache[action_id] = false
		return nil
	end

	local icons_dir = self.path .. "/icons"
	for _, basename in ipairs(candidates) do
		for _, ext in ipairs(PLUGIN_ICON_EXTENSIONS) do
			local path = icons_dir .. "/" .. basename .. ext
			if fileExists(path) then
				self.plugin_icon_cache[action_id] = path
				return path
			end
		end
	end

	self.plugin_icon_cache[action_id] = false
	return nil
end

-- Icon (or text-fallback) spec for a single footer button. Priority order:
-- 1. User-chosen custom SVG icon (floatingdictionary-images/), if set and
--    the file still exists.
-- 2. This plugin's own bundled icon (icons/), if present for this action.
-- 3. Text label -- the user's custom text if set, otherwise the default
--    single-letter initial.
-- A custom icon whose file has since been deleted is treated as "not set"
-- by getActionCustomIcon, so step 3 (not a blank/broken button) is what the
-- user sees in that case. Every action in ACTIONS goes through this same
-- three-step chain -- none is hardcoded to a fixed icon/text anymore, so
-- every button is equally customizable via "Buttons shown in preview".
function FloatingDictionary:getActionIconSpec(action_id)
	local action = self:getActionById(action_id)
	if not action then
		return { icon = ICON_SEARCH }
	end

	local custom_icon = self:getActionCustomIcon(action_id)
	if custom_icon then
		return { icon_file = custom_icon }
	end

	local plugin_icon = self:getPluginIconFile(action_id)
	if plugin_icon then
		return { icon_file = plugin_icon }
	end

	-- Fallback intentionally uses gettext labels from KOReader's catalog,
	-- unless the user has set their own custom text for this button (see
	-- getActionButtonLabel). Reduced to a single capitalized initial by
	-- default so it always fits the button instead of being cut off; a
	-- custom label is shown as-is, and makeButtons() sizes the button to
	-- the label's own natural width so even a long custom label renders
	-- in full instead of being truncated.
	return { text = self:getActionButtonLabel(action) }
end

-- Same pattern as genDictionaryOrderMenu: tap a row (radio) to select a
-- button, then "Move up"/"Move down" reorders it. Visibility keeps its own
-- explicit checkbox-style row (independent of selection) so hiding/showing
-- a button doesn't require selecting it first. Every callback rebuilds
-- touchmenu_instance.item_table from a fresh call to this function before
-- calling updateItems() -- calling updateItems() alone would repaint the
-- same stale closures (captured over the old order) without moving
-- anything, exactly like the earlier dictionary-order bug.
function FloatingDictionary:genVisibleActionsMenu()
	local orderable = {}
	for _, action in ipairs(self:getOrderedActions()) do
		-- "Buttons shown in preview" governs *text* buttons only (Highlight,
		-- Wikipedia, Translate, Search, Save for review, ...). Anything with
		-- a "kind" is an icon-type entry -- the nav arrows, the
		-- external-plugins group marker, or an individual other-plugin
		-- button -- and belongs to its own dedicated control instead (nav
		-- arrows are not user-toggled here; other-plugin buttons live in
		-- "Other plugins", see genOtherPluginsMenu).
		--
		-- This is a deliberate guarantee of issue #3: the "Buttons shown in
		-- preview" list must never include button icons.
		if not action.kind then
			table.insert(orderable, action)
		end
	end

	if #orderable == 0 then
		return {
			{
				text = _("No buttons available."),
				enabled = false,
			},
		}
	end

	self._action_order_selected = self._action_order_selected or orderable[1].id
	local selected_still_present = false
	for _, action in ipairs(orderable) do
		if action.id == self._action_order_selected then
			selected_still_present = true
			break
		end
	end
	if not selected_still_present then
		self._action_order_selected = orderable[1].id
	end

	local function refresh(touchmenu_instance)
		if not touchmenu_instance then
			return
		end
		touchmenu_instance.item_table = self:genVisibleActionsMenu()
		touchmenu_instance:updateItems()
	end

	local items = {}

	table.insert(items, {
		text = _("Tap a button to select it, then use \"Move up\" / \"Move down\" to set its position. Use the checkbox row to show/hide it."),
		enabled = false,
		separator = true,
	})

	table.insert(items, {
		text_func = function()
			local action = self:getActionById(self._action_order_selected)
			return T(_("Move up: %1"), action and action.label or self._action_order_selected)
		end,
		keep_menu_open = true,
		callback = function(touchmenu_instance)
			self:moveAction(self._action_order_selected, -1)
			refresh(touchmenu_instance)
		end,
	})
	table.insert(items, {
		text_func = function()
			local action = self:getActionById(self._action_order_selected)
			return T(_("Move down: %1"), action and action.label or self._action_order_selected)
		end,
		keep_menu_open = true,
		callback = function(touchmenu_instance)
			self:moveAction(self._action_order_selected, 1)
			refresh(touchmenu_instance)
		end,
	})
	table.insert(items, {
		text_func = function()
			local action = self:getActionById(self._action_order_selected)
			local visible = self:isActionVisible(self._action_order_selected)
			return T(visible and _("Hide: %1") or _("Show: %1"), action and action.label or self._action_order_selected)
		end,
		keep_menu_open = true,
		callback = function(touchmenu_instance)
			self:setActionVisible(self._action_order_selected, not self:isActionVisible(self._action_order_selected))
			refresh(touchmenu_instance)
		end,
	})
	table.insert(items, {
		text_func = function()
			local action = self:getActionById(self._action_order_selected)
			local custom = self:getActionCustomLabel(self._action_order_selected)
			local current = custom or (action and getButtonInitial(action.short_label or action.label)) or "?"
			return T(_("Button text: %1 (currently \"%2\")"),
				action and action.label or self._action_order_selected, current)
		end,
		keep_menu_open = true,
		callback = function(touchmenu_instance)
			self:showActionCustomLabelDialog(self._action_order_selected, touchmenu_instance)
		end,
	})
	table.insert(items, {
		text_func = function()
			local action = self:getActionById(self._action_order_selected)
			local icon_path = self:getActionCustomIcon(self._action_order_selected)
			local current = icon_path and icon_path:match("([^/]+)$") or _("none, using text")
			return T(_("Button icon: %1 (currently: %2)"),
				action and action.label or self._action_order_selected, current)
		end,
		separator = true,
		keep_menu_open = true,
		sub_item_table_func = function()
			return self:genActionCustomIconMenu(self._action_order_selected)
		end,
	})

	for pos, action in ipairs(orderable) do
		local action_id = action.id
		table.insert(items, {
			text_func = function()
				local visibility = self:isActionVisible(action_id) and _("shown") or _("hidden")
				return T("%1. %2 (%3)", pos, action.label, visibility)
			end,
			radio = true,
			checked_func = function()
				return self._action_order_selected == action_id
			end,
			keep_menu_open = true,
			callback = function(touchmenu_instance)
				self._action_order_selected = action_id
				refresh(touchmenu_instance)
			end,
		})
	end

	return items
end

-- Small text-input dialog for setting (or clearing) one footer button's
-- custom label. Reuses the same InputDialog pattern as the other numeric
-- dialogs above (showCardHeightDialog, etc.), just with a plain text field
-- instead of input_type = "number". Leaving the field blank and saving
-- clears the custom label, which makes the button fall back to its default
-- initial letter -- exactly the "leave empty to reset" behavior asked for.
-- A separate "Reset to default" button is also offered for a one-tap clear
-- without having to manually empty the field first.
function FloatingDictionary:showActionCustomLabelDialog(action_id, touchmenu_instance, refresh_menu_func, opts)
	local action = self:getActionById(action_id)
	if not action then
		return
	end
	opts = opts or {}

	refresh_menu_func = refresh_menu_func or self.genVisibleActionsMenu

	local get_label = opts.get or function(id) return self:getActionCustomLabel(id) end
	local set_label = opts.set or function(id, text) self:setActionCustomLabel(id, text) end
	local current = get_label(action_id)

	local dialog
	dialog = InputDialog:new{
		title = T(_("Button text: %1"), action.label),
		description = opts.description
			or _("Text shown on this button in the popup. Leave blank to use the default single-letter icon."),
		input = current or "",
		input_hint = opts.input_hint or getButtonInitial(action.short_label or action.label),
		buttons = {
			{
				{
					text = _("Cancel"),
					id = "close",
					callback = function()
						UIManager:close(dialog)
					end,
				},
				{
					text = _("Reset to default"),
					callback = function()
						set_label(action_id, nil)
						UIManager:close(dialog)
						if touchmenu_instance then
							touchmenu_instance.item_table = refresh_menu_func(self)
							touchmenu_instance:updateItems()
						end
					end,
				},
				{
					text = _("Save"),
					is_enter_default = true,
					callback = function()
						local input_text = dialog:getInputText()
						set_label(action_id, input_text)
						UIManager:close(dialog)
						if touchmenu_instance then
							touchmenu_instance.item_table = refresh_menu_func(self)
							touchmenu_instance:updateItems()
						end
					end,
				},
			},
		},
	}
	UIManager:show(dialog)
	dialog:onShowKeyboard()
end

-- Radio-button submenu for picking a button's icon: "None (use text)" at
-- the top, then one entry per .svg file found in floatingdictionary-images/
-- (scanned fresh every time the submenu opens, so a file dropped in or
-- removed since the menu was last opened is picked up immediately, no
-- restart needed). The user never types a filename or path -- they just tap
-- the icon they want from the list, exactly like picking a font from
-- "Preview font" (genFontFamilyMenu) above.
function FloatingDictionary:genActionCustomIconMenu(action_id)
	local items = {}

	table.insert(items, {
		text = _("None (use text)"),
		radio = true,
		checked_func = function()
			return self:getActionCustomIcon(action_id) == nil
		end,
		callback = function()
			self:setActionCustomIcon(action_id, nil)
		end,
	})

	local dir = self:getCustomIconsDir()
	local icons = self:getAvailableCustomIcons()

	if #icons == 0 then
		table.insert(items, {
			text = dir
				and T(_("No .svg files found in %1"), CUSTOM_ICONS_DIR_NAME)
				or _("Plugin folder not found."),
			enabled = false,
		})
		return items
	end

	for _, filename in ipairs(icons) do
		local fullpath = dir .. "/" .. filename
		table.insert(items, {
			text = filename,
			radio = true,
			checked_func = function()
				return self:getActionCustomIcon(action_id) == fullpath
			end,
			callback = function()
				self:setActionCustomIcon(action_id, filename)
			end,
		})
	end

	items.max_per_page = 8
	return items
end

-- Centered popup opened from the gear button next to the word: one row per
-- footer button, showing its compact letter, its full name, and an explicit
-- checkbox (checked = shown, empty = hidden), plus its own ↑/↓ chips to
-- reorder it. The whole popup is rebuilt after every tap so the checkbox and
-- arrows immediately reflect the new state. Reuses the same persisted
-- settings as the plugin submenu (genVisibleActionsMenu).
function FloatingDictionary:showButtonSettingsMenu(on_close)
	self._ext_actions = nil
	local CHECKBOX_ON = "☑"
	local CHECKBOX_OFF = "☐"
	local RADIO_ON = "●"
	local RADIO_OFF = "○"
	local ROW_HEIGHT = Screen:scaleBySize(50)
	local ARROW_WIDTH = Screen:scaleBySize(50)
	-- Narrower than ARROW_WIDTH since "<<"/">>" is a shorter label than the
	-- ‹›-style icon chips; keeps the page-number label from getting too
	-- cramped in between all four pager chips.
	local JUMP_WIDTH = Screen:scaleBySize(38)
	local POPUP_WIDTH = math.floor(Screen:getWidth() * 0.82)
	local TAB_WIDTH = math.floor(POPUP_WIDTH / 2)
	local row_face = Font:getFace("cfont", UI_FONT_SIZE)
	local popup

	-- Which of the two tabs is currently shown. Persists only for the
	-- lifetime of this popup (not saved), so it always opens on "buttons".
	local current_tab = "buttons"
	-- Current page within the Font tab's list (reset to 1 every time the
	-- Font tab is entered). Paginated, rather than scrollable, so the
	-- popup's box is always exactly the same size as the Buttons tab.
	local font_page = 1

	local function closePopup()
		if popup then
			pcall(function()
				UIManager:close(popup)
			end)
			popup = nil
		end
	end

	local function makeChip(text, width, callback, align, bold, disabled)
		return PreviewButton:new({
			text = text,
			face = row_face,
			width = width,
			height = ROW_HEIGHT,
			align = align or "center",
			callback = callback,
			bold = bold,
			disabled = disabled,
		})
	end

	local function makeIconChip(icon, width, callback)
		return PreviewButton:new({
			icon = icon,
			width = width,
			height = ROW_HEIGHT,
			icon_width = KOREADER_ICON_SIZE,
			icon_height = KOREADER_ICON_SIZE,
			callback = callback,
		})
	end

	local function makeSeparatorLine()
		return LineWidget:new({
			background = Blitbuffer.COLOR_LIGHT_GRAY,
			dimen = Geom:new({ w = POPUP_WIDTH, h = BUTTON_SEPARATOR_WIDTH }),
		})
	end

	local function makeBlankRow()
		return HorizontalGroup:new({ makeChip("", POPUP_WIDTH, nil, "left") })
	end

	-- Number of rows the Buttons tab shows (fixed for a given install: all
	-- actions plus the two nav arrows and the external-plugins group).
	-- Used as the Font tab's page size too, so both tabs always render the
	-- exact same box size.
	local function getButtonsTabRowCount()
		local ordered_actions = self:getOrderedActions()
		return #ordered_actions
	end

	local rebuild -- forward declaration, referenced by row callbacks below

	-- Header ("Floating Dictionary buttons" + close) plus the two-tab bar
	-- used by both tabs' content.
	local function buildHeaderRows()
		local rows = {}

		table.insert(rows, HorizontalGroup:new({
			makeChip(_("Floating Dictionary settings"), POPUP_WIDTH - ARROW_WIDTH, nil, "left"),
			makeChip("✕", ARROW_WIDTH, function()
				popup:onClose()
			end),
		}))
		table.insert(rows, makeSeparatorLine())

		-- Active tab is marked with a bullet and bold text; tapping either
		-- tab (even the active one) just re-renders that tab's content.
		local buttons_label = (current_tab == "buttons" and "● " or "") .. _("Buttons")
		local font_label = (current_tab == "font" and "● " or "") .. _("Font")
		table.insert(rows, HorizontalGroup:new({
			makeChip(buttons_label, TAB_WIDTH, function()
				current_tab = "buttons"
				rebuild()
			end, "center", current_tab == "buttons"),
			makeChip(font_label, POPUP_WIDTH - TAB_WIDTH, function()
				if current_tab ~= "font" then
					font_page = 1
				end
				current_tab = "font"
				rebuild()
			end, "center", current_tab == "font"),
		}))
		table.insert(rows, makeSeparatorLine())

		return rows
	end

	local function buildButtonRows()
		local rows = {}

		local ordered_actions = self:getOrderedActions()
		local visible_ids = {}
		for _, action in ipairs(ordered_actions) do
			table.insert(visible_ids, action.id)
		end

		for list_pos, action_id in ipairs(visible_ids) do
			local action = self:getActionById(action_id)
			local initial = self:getActionButtonLabel(action)
			local is_first = list_pos == 1
			local is_last = list_pos == #visible_ids
			local arrow_count = (is_first and 0 or 1) + (is_last and 0 or 1)

			local row_widgets = {}

			local checkbox = self:isActionVisible(action.id) and CHECKBOX_ON or CHECKBOX_OFF
			table.insert(row_widgets, makeChip(
				string.format("%s  %s  %s", checkbox, initial, action.label),
				POPUP_WIDTH - arrow_count * ARROW_WIDTH,
				function()
					self:setActionVisible(action.id, not self:isActionVisible(action.id))
					rebuild()
				end,
				"left"
			))

			-- ↑ and ↓ are two separate tappable chips (not one shared zone),
			-- so either can be pressed on its own, and they always sit at
			-- the right edge of the row. Whichever direction has nowhere
			-- left to go is simply left out.
			if not is_first then
				table.insert(row_widgets, makeChip("↑", ARROW_WIDTH, function()
					self:moveAction(action.id, -1)
					rebuild()
				end))
			end
			if not is_last then
				table.insert(row_widgets, makeChip("↓", ARROW_WIDTH, function()
					self:moveAction(action.id, 1)
					rebuild()
				end))
			end

			table.insert(rows, HorizontalGroup:new(row_widgets))
			table.insert(rows, makeSeparatorLine())
		end

		return rows
	end

	-- Reuses genFontFamilyMenu()'s items (built for the native KOReader
	-- menu) so the font list logic only lives in one place; here we just
	-- render each item as a full-width tappable row instead. Paginated to
	-- exactly getButtonsTabRowCount() rows per page (blank rows pad out a
	-- short last page), so this tab is always the same box size as Buttons.
	-- Shared by buildFontRows() and the swipe handler so both agree on how
	-- many pages the Font tab currently has.
	local function getFontTotalPages()
		local per_page = math.max(1, getButtonsTabRowCount())
		local count = #self:genFontFamilyMenu()
		return math.max(1, math.ceil(count / per_page))
	end

	local function buildFontRows()
		local rows = {}
		local font_items = self:genFontFamilyMenu()
		local per_page = math.max(1, getButtonsTabRowCount())
		local total_pages = getFontTotalPages()
		if font_page > total_pages then
			font_page = total_pages
		end

		local start_idx = (font_page - 1) * per_page + 1
		local end_idx = math.min(#font_items, start_idx + per_page - 1)

		for idx = start_idx, end_idx do
			local item = font_items[idx]
			local label = item.text_func and item.text_func() or item.text
			local checked = item.checked_func and item.checked_func()
			local marker = checked and RADIO_ON or RADIO_OFF

			table.insert(rows, HorizontalGroup:new({
				makeChip(
					string.format("%s  %s", marker, label),
					POPUP_WIDTH,
					function()
						if item.callback then
							item.callback()
						end
						-- Selecting a font shouldn't require closing this
						-- menu to see it take effect: refresh the dictionary
						-- popup underneath immediately, then rebuild() puts
						-- this settings card back on top of it.
						if on_close then
							on_close()
						end
						rebuild()
					end,
					"left"
				),
			}))
			table.insert(rows, makeSeparatorLine())
		end

		-- Pad a short last page with blank rows so every page (and the
		-- Buttons tab) renders at exactly the same height.
		local shown = math.max(0, end_idx - start_idx + 1)
		for _ = shown + 1, per_page do
			table.insert(rows, makeBlankRow())
			table.insert(rows, makeSeparatorLine())
		end

		if total_pages > 1 then
			table.insert(rows, HorizontalGroup:new({
				makeChip("<<", JUMP_WIDTH, function()
					if font_page > 1 then
						font_page = 1
						rebuild()
					end
				end, "center", false, font_page <= 1),
				makeIconChip(ICON_PREVIOUS, ARROW_WIDTH, function()
					if font_page > 1 then
						font_page = font_page - 1
						rebuild()
					end
				end),
				makeChip(
					string.format("%d / %d", font_page, total_pages),
					POPUP_WIDTH - 2 * ARROW_WIDTH - 2 * JUMP_WIDTH,
					nil
				),
				makeIconChip(ICON_NEXT, ARROW_WIDTH, function()
					if font_page < total_pages then
						font_page = font_page + 1
						rebuild()
					end
				end),
				makeChip(">>", JUMP_WIDTH, function()
					if font_page < total_pages then
						font_page = total_pages
						rebuild()
					end
				end, "center", false, font_page >= total_pages),
			}))
		end

		return rows
	end

	local function buildRows()
		local rows = buildHeaderRows()
		if current_tab == "font" then
			for _, row in ipairs(buildFontRows()) do
				table.insert(rows, row)
			end
		else
			for _, row in ipairs(buildButtonRows()) do
				table.insert(rows, row)
			end
		end
		return rows
	end

	rebuild = function()
		closePopup()
		popup = FloatingDictionaryButtonSettingsPopup:new({
			body = VerticalGroup:new(buildRows()),
			close_callback = on_close,
			border_thickness = self:getPopupBorderThickness(),
			border_color = self:getPopupBorderColor(),
			-- West/east swipe pages the Font list, same convention the
			-- dictionary popup uses to flip between results. Only wired up
			-- while the Font tab is showing; ignored on the Buttons tab.
			on_swipe = function(direction)
				if current_tab ~= "font" then
					return false
				end

				local total_pages = getFontTotalPages()
				if direction == "west" and font_page < total_pages then
					font_page = font_page + 1
					rebuild()
					return true
				elseif direction == "east" and font_page > 1 then
					font_page = font_page - 1
					rebuild()
					return true
				end

				return false
			end,
		})
		UIManager:show(popup)
	end

	rebuild()
end

-- Cascade stack helpers -------------------------------------------------
-- These operate on self.popup_stack / self.cascade_history, which are kept
-- in lockstep: popup_stack[i] is always the card currently showing
-- cascade_history[i]. self.current_popup is kept pointing at the top of the
-- stack purely for backwards compatibility with older code paths.

-- Closes and removes the single topmost card, without touching anything
-- below it (which is already alive and simply becomes visible again).
-- Returns the cascade_history frame that was removed, if any.
-- @param invoke_callback (default true) whether to fire that frame's own
--        dict_close_callback; pass false when ownership of it is being
--        handed off elsewhere (e.g. to the native dictionary popup).
function FloatingDictionary:closeStackTop(invoke_callback)
	local stack = self.popup_stack
	if not stack or #stack == 0 then
		-- Nothing left in popup_stack to animate/close (e.g. this card was
		-- already hidden earlier by hideOlderStackCards when a newer cascade
		-- step was shown on top of it). Still pop the matching cascade_history
		-- frame so the two stay in lockstep, but skip the animation/close of
		-- an already-gone widget: animating a widget that isn't actually the
		-- current top of UIManager's window stack corrupts its repaint state
		-- and is what was causing the freeze/crash when returning via the
		-- breadcrumb.
		local frame = table.remove(self.cascade_history)
		if invoke_callback ~= false and frame and frame.dict_close_callback then
			pcall(frame.dict_close_callback)
		end
		return frame
	end

	local popup = table.remove(stack)
	pcall(function()
		FloatingDictAnim.animateClose(popup, true)
	end)
	self.current_popup = stack[#stack]

	local frame = table.remove(self.cascade_history)
	if invoke_callback ~= false and frame and frame.dict_close_callback then
		pcall(frame.dict_close_callback)
	end
	return frame
end

-- Closes the FloatingActionMenu (Highlight/Add Note card for a phrase
-- selection), if one is currently shown. Idempotent/safe to call when none
-- is open. Kept separate from the dictionary popup_stack machinery (it's
-- never pushed onto/popped off that stack, and never counted as a cascade
-- frame) since it's a sibling card, not part of the dictionary cascade.
function FloatingDictionary:closeActionMenu()
	if self.action_menu_popup then
		local popup = self.action_menu_popup
		self.action_menu_popup = nil
		pcall(function()
			FloatingDictAnim.animateClose(popup, true)
		end)
	end
end

-- Moves the small action menu back to the very top of the window stack, if
-- it's currently showing. UIManager:show always inserts a widget above every
-- other non-modal widget already shown -- so re-showing the SAME (already
-- open) action menu widget just re-inserts it at the top again, with no
-- visible change (same widget, same position, same content), while
-- guaranteeing it keeps receiving taps meant for it instead of silently
-- ending up buried under a dictionary card shown/rebuilt afterwards.
function FloatingDictionary:keepActionMenuOnTop()
	if not self.action_menu_popup then
		return
	end
	pcall(function()
		UIManager:show(self.action_menu_popup)
	end)
end

-- Closes every card in the stack, bottom to top. Used when a brand new
-- (non-cascaded) lookup starts and should replace the whole trail.
function FloatingDictionary:closeAllCards(invoke_callbacks)
	self:closeActionMenu()
	while self.popup_stack and #self.popup_stack > 0 do
		self:closeStackTop(invoke_callbacks)
	end
end

-- Dismisses the whole cascade (tap-outside/swipe/Back on the topmost card):
-- closes every card in the stack and ends the lookup session, clearing the
-- book highlight/selection tied to the root lookup.
function FloatingDictionary:popCard()
	local dict_self = self.cascade_dict_self
	self:closeAllCards()
	self.cascade_history = {}
	self.cascade_dict_self = nil
	self.selection_snapshot = nil
	self:clearOriginalHighlight(dict_self)
	self:clearSelection()

	return true
end

function FloatingDictionary:destroy()
	self:closeActionMenu()
	self:closeAllCards(false)
	if self.pending_word_review_task then
		pcall(function()
			UIManager:unschedule(self.pending_word_review_task)
		end)
		self.pending_word_review_task = nil
	end
	if self.close_review_popup then
		pcall(self.close_review_popup)
	end

	if self.patched_dictionary and self.original_showDict and self.patched_dictionary._floatingdictionary_patched then
		self.patched_dictionary.showDict = self.original_showDict
		self.patched_dictionary._floatingdictionary_patched = nil
	end

	self.original_showDict = nil
	self.patched_dictionary = nil
	self.selection_snapshot = nil
	self.plugin_icon_cache = nil
	self.cascade_history = {}
	self.cascade_dict_self = nil
	self.word_review_shown_for_this_book = false
	self:resetNativeDictionaryPopupGuard()

	if WidgetContainer.destroy then
		WidgetContainer.destroy(self)
	end
end

-- Highlight menu absorption --------------------------------------------------
-- KOReader's own ReaderHighlight module normally adds a top-level
-- "Highlights" entry to the settings menu (style picker, color, gray
-- opacity, line height, note marker, "apply to all", PDF write-in toggle).
-- This wraps ReaderHighlight:addToMainMenu so that, right after it builds
-- that entry as usual (nothing about how it's built changes), this plugin:
--   1. Captures its sub_item_table so Floating Dictionary's own
--      "Highlight styles" entry (see genMergedHighlightStylesMenu) can show
--      the exact same items, with the exact same callbacks -- no
--      duplication, no reimplementation, no behavior change.
--   2. Removes the top-level menu_items.highlight_options entry so
--      "Highlights" no longer appears as its own independent menu.
-- Wrapping (rather than editing readerhighlight.lua directly) means this
-- keeps working across KOReader updates to that file, and wrapping happens
-- once per ReaderHighlight instance via an idempotency guard, so re-opening
-- the menu repeatedly or switching documents is safe.
function FloatingDictionary:patchHighlightMenu()
	local highlight = self.ui and self.ui.highlight

	if not highlight then
		logger.warn("FloatingDictionary: ReaderHighlight not available.")
		return
	end

	if highlight._floatingdictionary_menu_patched then
		return
	end
	highlight._floatingdictionary_menu_patched = true

	local original_addToMainMenu = highlight.addToMainMenu
	local plugin = self

	highlight.addToMainMenu = function(highlight_self, menu_items)
		-- Let ReaderHighlight build menu_items.highlight_options exactly as
		-- it always has -- same items, same callbacks, same behavior.
		original_addToMainMenu(highlight_self, menu_items)

		local ok, err = pcall(function()
			if menu_items.highlight_options and menu_items.highlight_options.sub_item_table then
				-- Fix a stock KOReader bug in "Apply current style and color
				-- to all highlights": unlike the per-item style/color editor
				-- (ReaderHighlight:editHighlightStyle / editHighlightColor,
				-- which both fire an "AnnotationsModified" event after
				-- changing an item), the "apply to all" callback only calls
				-- UIManager:setDirty(self.dialog, "ui") after updating every
				-- annotation's drawer/color. setDirty alone does not
				-- invalidate crengine's own highlight render cache, so nothing
				-- visibly changes -- not even after turning pages -- even
				-- though the underlying annotation data was updated
				-- correctly. Wrapping this one item's callback (found by its
				-- known text, since it isn't its own named function) to also
				-- fire "AnnotationsModified" for every touched annotation,
				-- exactly like the individual editors do, is the minimal fix:
				-- it does not touch how the confirmation dialog or the
				-- counting/notification logic work, only adds the missing
				-- refresh step after they run.
				for _idx, item in ipairs(menu_items.highlight_options.sub_item_table) do
					if item.text == _("Apply current style and color to all highlights")
						and type(item.callback) == "function" and not item._floatingdictionary_refresh_patched then
						local original_callback = item.callback
						item._floatingdictionary_refresh_patched = true
						item.callback = function(...)
							-- The original callback shows a ConfirmBox and
							-- only updates annotations inside *its*
							-- ok_callback, once the user actually confirms.
							-- To fire the refresh at the right time (after
							-- confirmation, not right after the dialog is
							-- merely shown), this temporarily wraps
							-- UIManager:show for the duration of the
							-- original callback: if the widget it's asked to
							-- show is a ConfirmBox with an ok_callback (which
							-- is exactly what the original callback creates),
							-- that ok_callback is wrapped to run the refresh
							-- afterwards. Any other widget shown during this
							-- window (there shouldn't be any) passes through
							-- untouched.
							local original_show = UIManager.show
							UIManager.show = function(ui_self, widget, ...)
								local ok_wrap, err_wrap = pcall(function()
									if widget and widget.ok_callback and type(widget.ok_callback) == "function"
										and not widget._floatingdictionary_refresh_patched then
										local original_ok_callback = widget.ok_callback
										widget._floatingdictionary_refresh_patched = true
										widget.ok_callback = function(...)
											original_ok_callback(...)
											local ok_refresh, err_refresh = pcall(function()
												if highlight_self.ui and highlight_self.ui.annotation and highlight_self.ui.annotation.annotations then
													for _, annotation in ipairs(highlight_self.ui.annotation.annotations) do
														if annotation.drawer then
															highlight_self.ui:handleEvent(Event:new("AnnotationsModified", { annotation }))
														end
													end
												end
											end)
											if not ok_refresh then
												logger.warn("FloatingDictionary: failed to refresh highlights after 'apply to all':", err_refresh)
											end
										end
									end
								end)
								if not ok_wrap then
									logger.warn("FloatingDictionary: failed to wrap 'apply to all' confirmation:", err_wrap)
								end
								return original_show(ui_self, widget, ...)
							end

							local ok_call, err_call = pcall(original_callback, ...)

							UIManager.show = original_show

							if not ok_call then
								logger.warn("FloatingDictionary: 'apply to all' callback failed:", err_call)
							end
						end
					end
				end

				-- Re-captured every time this runs, so it always reflects
				-- current native items (e.g. the PDF write-in toggle,
				-- which only appears for is_pdf documents).
				local sub_items = menu_items.highlight_options.sub_item_table

				-- Drop the trailing " ★" default-style marker from the style
				-- radio buttons' text_func (e.g. "Lighten ★" -> "Lighten"),
				-- leaving the plain style name with no extra decoration.
				for _idx, item in ipairs(sub_items) do
					if item.radio and type(item.text_func) == "function" and not item._floatingdictionary_star_stripped then
						local original_text_func = item.text_func
						item._floatingdictionary_star_stripped = true
						item.text_func = function()
							local text = original_text_func()
							text = text:gsub("%s*\xE2\x98\x85%s*$", "")
							return text
						end
					end
				end

				-- Remove the items this plugin's simplified menu no longer
				-- needs: Highlight colour, Gray highlight opacity, Highlight
				-- line height, and Note marker. Matched by their known
				-- text/text_func output so this keeps working even if
				-- ReaderHighlight reorders its own sub_item_table, and
				-- doesn't touch anything else (style radios, "Apply to all",
				-- PDF write-in) since those are left in place untouched.
				local HIDDEN_NATIVE_PREFIXES = {
					_("Highlight color: "), -- KOReader menu text (US spelling)
					_("Gray highlight opacity: "),
					_("Highlight line height: "),
					_("Note marker: "),
				}
				local filtered_items = {}
				for _idx, item in ipairs(sub_items) do
					local item_text = item.text
					if not item_text and type(item.text_func) == "function" then
						local ok_text, text_result = pcall(item.text_func)
						if ok_text then
							item_text = text_result
						end
					end
					local hidden = false
					if item_text then
						for _, prefix in ipairs(HIDDEN_NATIVE_PREFIXES) do
							if item_text:sub(1, #prefix) == prefix then
								hidden = true
								break
							end
						end
					end
					if not hidden then
						table.insert(filtered_items, item)
					end
				end

				-- Move "Apply current style and color to all highlights" to
				-- the very front of the menu, ahead of the style radios and
				-- everything else, per the requested menu ordering. Every
				-- other item keeps its existing relative order.
				local apply_index = nil
				for idx, item in ipairs(filtered_items) do
					if item.text == _("Apply current style and color to all highlights") then
						apply_index = idx
						break
					end
				end
				if apply_index then
					local apply_item = table.remove(filtered_items, apply_index)
					apply_item.separator = true
					table.insert(filtered_items, 1, apply_item)
				end

				-- Clear any leftover separator on what is now the last item
				-- (it may have been "Apply to all"'s old neighbour) so the
				-- menu doesn't end with a stray divider line, then restore
				-- the separator that used to follow the style radio group.
				for idx, item in ipairs(filtered_items) do
					if item.radio and (not filtered_items[idx + 1] or not filtered_items[idx + 1].radio) then
						item.separator = true
					end
				end

				plugin.native_highlight_sub_items = filtered_items
			end
			-- Hide the independent top-level entry; it now lives inside
			-- Floating Dictionary -> Highlight styles instead.
			menu_items.highlight_options = nil
		end)
		if not ok then
			logger.warn("FloatingDictionary: failed to fold Highlights menu into Floating Dictionary:", err)
		end
	end
end

-- Dictionary interception ----------------------------------------------------

function FloatingDictionary:patchDictionary()
	local dictionary = self.ui and self.ui.dictionary

	if not dictionary then
		logger.warn("FloatingDictionary: ReaderDictionary not available.")
		return
	end

	if dictionary._floatingdictionary_patched then
		return
	end

	-- Intercept the modern dictionary button registration API
	-- (ReaderDictionary:addToDictButtons), used by newer KOReader-version
	-- plugins (e.g. X-Ray) instead of firing the legacy "DictButtonsReady"
	-- event. Buttons registered this way are stored in a module-level
	-- shared table (not per-instance, since this patch only ever runs
	-- once per app run) so discoverExternalButtons can harvest them
	-- alongside the legacy ones. The original method is still called
	-- through so the native dictionary popup keeps working exactly as
	-- before.
	if type(dictionary.addToDictButtons) == "function" and not dictionary._floatingdictionary_addbuttons_patched then
		local original_addToDictButtons = dictionary.addToDictButtons
		dictionary.addToDictButtons = function(dict_self, spec)
			if spec and spec.id then
				modern_plugin_buttons_shared[spec.id] = spec
			end
			return original_addToDictButtons(dict_self, spec)
		end
		dictionary._floatingdictionary_addbuttons_patched = true
	end

	self.original_showDict = dictionary.showDict
	self.patched_dictionary = dictionary

	local plugin = self

	dictionary.showDict = function(dict_self, word, results, boxes, link, dict_close_callback)
		plugin.enabled = plugin:isPreviewEnabled()

		-- Kobo-style selection interception ------------------------------
		--
		-- KOReader always routes a hold-release selection through the
		-- dictionary lookup machinery first (see ReaderHighlight:lookup /
		-- onHoldRelease upstream), regardless of whether the user selected
		-- one word or a whole sentence -- it's only here, once showDict is
		-- called, that this plugin gets a reliable look at what was
		-- actually selected. That makes showDict the correct interception
		-- point to show the Highlight/Add Note card: a single-word (or
		-- single-compound-word) selection still opens the definition
		-- exactly as before, but now *also* gets the Highlight/Add Note
		-- card alongside it, same as a multi-word phrase does.
		--
		-- This check runs *before* the "floating dictionary enabled" and
		-- "no results" checks below, on purpose: the small menu
		-- (isSmallMenuEnabled) is its own independent on/off switch from
		-- the floating dictionary card (isPreviewEnabled), so it must fire
		-- even when the floating dictionary itself is turned off, or when a
		-- multi-word phrase has no matching dictionary headword at all
		-- (results is nil/empty).
		--
		-- Deferred by a tick rather than called inline: when the floating
		-- dictionary is also enabled, this falls through below into
		-- showPreview(), which synchronously calls closeAllCards() to clear
		-- out any previous cascade -- and closeAllCards() also closes
		-- action_menu_popup (see closeAllCards above). Showing this card
		-- inline here meant it got created and then immediately closed
		-- again in the very same call stack, before ever reaching the
		-- screen. Scheduling it a tick later guarantees it runs after that
		-- synchronous closeAllCards() has already happened.
		local is_root_selection = link == nil and not plugin.pending_cascade_step
		if is_root_selection and not plugin.native_dict_popup_active and plugin:isSmallMenuEnabled() then
			UIManager:scheduleIn(0.05, function()
				plugin:showFloatingActionMenuForSelection(dict_self, word, boxes, dict_close_callback, results)
			end)
		end

		if not plugin.enabled or plugin.opening_original_popup then
			return plugin.original_showDict(dict_self, word, results, boxes, link, dict_close_callback)
		end

		-- No dictionary match for what is (now confirmed) a single-word/
		-- single-token selection: nothing for the floating preview to show,
		-- fall back to KOReader's normal handling (which will show its own
		-- "not found" message or a suggestion list, as appropriate).
		if not results or not results[1] then
			return plugin.original_showDict(dict_self, word, results, boxes, link, dict_close_callback)
		end

		-- Word review history is now recorded ONLY from the small selection
		-- menu's dedicated "Save for review" button (see
		-- addSelectionToWordReview / showFloatingActionMenuForSelection
		-- below), never automatically here on every real lookup.

		if plugin.native_dict_popup_active then
			local wrapped_close_callback = plugin:beginNativeDictionaryPopup(dict_close_callback)
			return plugin.original_showDict(dict_self, word, results, boxes, link, wrapped_close_callback)
		end

		plugin:rememberSelection(dict_self)

		if dict_self.dismissLookupInfo then
			pcall(function()
				dict_self:dismissLookupInfo()
			end)
		end

		return plugin:showPreview(dict_self, word, results, boxes, link, dict_close_callback)
	end

	dictionary._floatingdictionary_patched = true
end

-- Intercepts a *phrase* (2+ word) hold-release selection ONLY to implement
-- Smart Highlight (silently saving a plain highlight instead of opening the
-- dictionary) -- and, therefore, ONLY when both of these are true:
--   1. The plugin itself is enabled (isPreviewEnabled).
--   2. Smart Highlight is enabled (isSmartHighlightEnabled).
--
-- Whenever either is off -- plugin disabled, or Smart Highlight off with the
-- plugin otherwise enabled -- this falls straight through to
-- original_onHoldRelease unchanged, so KOReader's own "default_highlight_action"
-- setting (Settings -> Taps and gestures -> Long-press on text) and any other
-- plugin hooking the same selection flow (e.g. readermenuredesign's "search
-- dictionary on single-word selection") decide what happens, exactly as if
-- this plugin were not installed at all.
--
-- Both flags are re-read on every call (not cached from init/enable-toggle
-- time) so that toggling either one from the menu takes effect on the very
-- next selection, with no restart required.
--
-- Every other case -- select_mode (extended highlight drag), cascade
-- lookups, or anything else this file doesn't specifically recognise as a
-- root phrase selection -- also falls straight through to
-- original_onHoldRelease unchanged, so none of that existing behavior is
-- affected by this patch.
-- Monotonic clock in seconds, used to time how long the final hold of a
-- text selection lasted (see patchHoldRelease / issue #16).
local ok_time_mod, time_mod = pcall(require, "ui/time")
local function getMonotonicSeconds()
	if ok_time_mod and time_mod and time_mod.now and time_mod.to_s then
		return time_mod.to_s(time_mod.now())
	end
	local ok_socket, socket = pcall(require, "socket")
	if ok_socket and socket and socket.gettime then
		return socket.gettime()
	end
	return os.time()
end

-- Same threshold KOReader itself uses for a "long final hold"
-- (Settings -> Taps and gestures -> Long-press interval / highlight_long_hold_threshold_s).
local function getLongHoldThresholdSeconds()
	local saved = G_reader_settings and G_reader_settings:readSetting("highlight_long_hold_threshold_s")
	if type(saved) == "number" then
		return saved
	end
	local ok_gd, GestureDetector = pcall(require, "device/gesturedetector")
	if ok_gd and GestureDetector and type(GestureDetector.LONG_HOLD_INTERVAL_S) == "number" then
		return GestureDetector.LONG_HOLD_INTERVAL_S
	end
	return 3
end

function FloatingDictionary:patchHoldRelease()
	local highlight = self.ui and self.ui.highlight

	if not highlight then
		logger.warn("FloatingDictionary: ReaderHighlight not available.")
		return
	end

	if highlight._floatingdictionary_holdrelease_patched then
		return
	end

	local original_onHoldRelease = highlight.onHoldRelease
	if type(original_onHoldRelease) ~= "function" then
		return
	end

	-- FIX: "plugin" must be captured here as a local closing over "self"
	-- (the FloatingDictionary instance) -- exactly like patchDictionary()
	-- does above. Without this local, the body of onHoldRelease below reads
	-- "plugin" as an undeclared global (always nil), and
	-- "plugin.enabled = plugin:isPreviewEnabled()" then crashes KOReader
	-- with "attempt to index global 'plugin' (a nil value)" on every
	-- hold-release text selection, regardless of whether Smart Highlight or
	-- the plugin itself is enabled (the crash happens before either check).
	local plugin = self

	-- Very-long-press detection (github issue #16) -------------------------
	-- KOReader decides "long final hold" (-> native Highlight menu with
	-- Select / Search / other plugins' buttons) from ReaderHighlight's own
	-- long_hold_reached flag, which it only arms when it thinks the long
	-- hold would change the outcome (e.g. never when the default long-press
	-- action is already "ask"). Smart Highlight bypasses that whole flow
	-- for 2+ word selections, so it must do its own timing: it records when
	-- the hold timer was last (re)armed -- KOReader re-arms it on the initial
	-- hold and on every selection change while dragging, so the elapsed time
	-- is how long the finger has rested on the final selection -- and
	-- compares that against the same threshold KOReader uses.
	if not highlight._floatingdictionary_holdtimer_patched then
		local original_resetHoldTimer = highlight._resetHoldTimer
		if type(original_resetHoldTimer) == "function" then
			highlight._resetHoldTimer = function(hl_self, clear, ...)
				if clear then
					plugin.hold_timer_started_at = nil
				else
					plugin.hold_timer_started_at = getMonotonicSeconds()
				end
				return original_resetHoldTimer(hl_self, clear, ...)
			end
			highlight._floatingdictionary_holdtimer_patched = true
		end
	end

	highlight.onHoldRelease = function(hl_self, ...)
		-- Re-read both gates on every call (not cached) so toggling either
		-- one from the menu takes effect immediately, without a restart.
		plugin.enabled = plugin:isPreviewEnabled()

		-- Very long final hold: the user is asking for KOReader's native
		-- highlight menu instead of the default action, so Smart Highlight
		-- steps aside and the original onHoldRelease shows that menu (same as
		-- it already does for single words). Must be read BEFORE anything
		-- below (or the original) clears the hold timer.
		local long_final_hold = hl_self.long_hold_reached == true
		if not long_final_hold and plugin.hold_timer_started_at then
			long_final_hold = (getMonotonicSeconds() - plugin.hold_timer_started_at) >= getLongHoldThresholdSeconds()
		end
		if long_final_hold and not hl_self.long_hold_reached then
			-- Keep KOReader's own flag in sync with our timing, so the
			-- original onHoldRelease takes its "long final hold" branch too.
			hl_self.long_hold_reached = true
		end

		if plugin.enabled
			and self:isSmartHighlightEnabled()
			and not long_final_hold
			and not hl_self.clear_id
			and not hl_self.select_mode
			and hl_self.selected_text
			and hl_self.selected_text.text
			and isPhraseSelection(hl_self.selected_text.text) then
			-- Same hold-timer cleanup the original onHoldRelease performs
			-- right at its own entry point, before it ever branches on
			-- is_word_selection/default_highlight_action.
			hl_self:_resetHoldTimer(true)

			-- Smart Highlight: this selection is 2+ words, the plugin is
			-- enabled, and the user has opted in, so skip the dictionary
			-- flow entirely and silently create a plain highlight instead.
			return self:createSmartHighlight(hl_self)
		end

		-- Plugin disabled, Smart Highlight off, single-word selection,
		-- select_mode active, or any other case this plugin doesn't
		-- specifically recognise as a root phrase selection to smart-
		-- highlight: untouched, exactly the original behavior -- so
		-- KOReader's own "default_highlight_action" setting and any other
		-- plugin hooking this same selection flow decide what happens.
		return original_onHoldRelease(hl_self, ...)
	end

	highlight._floatingdictionary_holdrelease_patched = true
end

-- Silently turns a phrase (2+ word) selection into a plain KOReader
-- highlight when Smart Highlight is enabled -- see the check in
-- patchHoldRelease above, which is the only caller. No popup, card, or
-- dialog is shown; the reader just sees the selected text highlighted.
--
-- Deliberately calls ReaderHighlight:saveHighlight(true) directly rather
-- than showHighlightPrompt (used by the "Highlight" button elsewhere in
-- this file, see highlightSelection): saveHighlight(true) is the same
-- native, no-prompt entry point KOReader itself uses for a fully automatic
-- highlight, so the result -- style, color, opacity, PDF write-in, and
-- everything else driven by the user's current highlight settings -- is
-- identical to a manual highlight, with nothing shown on screen while it
-- happens.
--
-- hl_self.selected_text.pos0/pos1 are already populated at this point --
-- this runs directly inside ReaderHighlight's own onHoldRelease, from the
-- same selected_text KOReader just resolved for the hold-release gesture
-- itself -- so, unlike highlightSelection/addNoteForSelection elsewhere in
-- this file (which may run later, against a snapshotted/restored
-- selection), no highlightFromHoldPos() fallback is needed here.
function FloatingDictionary:createSmartHighlight(hl_self)
	if type(hl_self.saveHighlight) ~= "function" then
		logger.warn("FloatingDictionary: Smart Highlight unavailable (saveHighlight missing).")
		return true
	end

	-- Deferred by a tick, same as highlightSelection/addNoteForSelection
	-- elsewhere in this file: creating the highlight from inside the
	-- showDict/onHoldRelease callstack (itself invoked from deep inside the
	-- document engine's own event handling) can otherwise race with
	-- KOReader's own hold-release cleanup.
	UIManager:scheduleIn(0.05, function()
		local ok, err = pcall(function()
			hl_self:saveHighlight(true)

			-- Clears the transient selection overlay only -- the saved
			-- highlight annotation itself is independent of it and stays
			-- in the document, exactly as after a manual highlight.
			if type(hl_self.clear) == "function" then
				hl_self:clear()
			end
		end)

		if not ok then
			logger.warn("FloatingDictionary: Smart Highlight failed:", err)
		end
	end)

	return true
end

-- Shows the FloatingActionMenu "Highlight / Add Note" card for a phrase
-- selection, anchored to the screen edge opposite the dictionary definition
-- card (see shouldAnchorTop), so both can be visible together. Both buttons
-- call directly into this plugin's own existing highlightSelection/
-- addNoteForSelection helpers, which in turn call KOReader's native
-- ReaderHighlight:showHighlightPrompt / ReaderHighlight:addNote -- no
-- highlight/note logic of its own is reimplemented here.
--
-- dict_self is the ReaderDictionary instance showDict was called on (used
-- only to reach dismissLookupInfo / the shared highlight instance, exactly
-- like the rest of this file); dict_close_callback is whatever KOReader's
-- own lookup machinery expects to be invoked once whichever action the user
-- picks (Highlight/Add Note) is done with.
function FloatingDictionary:showFloatingActionMenuForSelection(dict_self, word, boxes, dict_close_callback, results)
	-- Snapshot the live selection now, same as the normal dictionary flow
	-- does a little further down showDict: by the time the user actually
	-- taps a button on this card, KOReader may already have cleared the
	-- live highlight.selected_text (e.g. once the dictionary popup below it
	-- opens/closes), so highlightSelection/addNoteForSelection restore from
	-- this snapshot via restoreSelection rather than relying on it still
	-- being live.
	self:rememberSelection(dict_self)

	-- Replace any action menu already on screen (e.g. from a previous
	-- selection) rather than stacking a second one.
	self:closeActionMenu()

	local plugin = self

	-- The word to actually save if the user taps "Save for review": the
	-- resolved dictionary headword when one was found (e.g. "sensatez"
	-- rather than the inflected "sensata" the user selected), same
	-- resolution logic the (now-removed) automatic recorder used to use --
	-- falls back to the raw selected text when there's no dictionary match
	-- (e.g. a multi-word phrase with no headword of its own).
	local review_word = word
	if results and results[1] then
		local ok_resolve, resolved = pcall(function()
			return plugin:getResolvedLookupWord(word, results)
		end)
		if ok_resolve and resolved and resolved ~= "" then
			review_word = resolved
		end
	end

	-- Plain-text definition (HTML-stripped) of the top dictionary match, if
	-- any -- passed through to "Save for review" so a mirrored Vocabulary
	-- Builder entry gets the actual definition instead of just the word
	-- repeated back. Explicitly excludes no-result placeholder entries
	-- (result.no_result -- see buildPreviewResults elsewhere in this file
	-- for the same check), whose "definition" is just a "No results."-style
	-- placeholder string, not real content: mirroring that in would have
	-- silently stored "No results." as the word's definition. nil (not an
	-- empty string) when there's no real match, so addSelectionToWordReview
	-- falls back to its own captured context instead.
	local review_definition = nil
	if results and results[1] and not results[1].no_result and results[1].definition then
		review_definition = htmlToPlainText(results[1].definition, 500)
	end

	-- Buttons shown are entirely user-configurable (up to
	-- SMALL_MENU_MAX_BUTTONS, in the user's chosen order) -- see
	-- genSmallMenuButtonsMenu / getSmallMenuButtonIds. Every candidate is a
	-- native KOReader action; none of them are reimplemented here, this just
	-- wires each configured id to the plugin's existing handler.
	--
	-- results/boxes are threaded through to runSmallMenuAction so external
	-- plugin buttons (ext:* ids) can be dispatched correctly: without the
	-- full dict context available, an external button had no way to run its
	-- own callback here and would silently do nothing. Ids are also
	-- de-duplicated and re-capped at SMALL_MENU_MAX_BUTTONS on this side of
	-- the boundary (the settings menu already enforces it, but a saved
	-- table from an earlier version or a hand-edited setting must not be
	-- able to sneak past the real render path).
	local actions = {}
	local seen_ids = {}
	local function add_action(action_id)
		if seen_ids[action_id] then
			return
		end
		if #actions >= SMALL_MENU_MAX_BUTTONS then
			return
		end
		local spec = self:getActionById(action_id)
		if not spec then
			return
		end
		seen_ids[action_id] = true
		-- Buttons from other plugins show the user's own Button Text when one
		-- is set (see genSmallMenuButtonsMenu > Other plugins); only the
		-- visible text changes, never the id or the action it runs.
		local button_text = spec.short_label or spec.label
		if spec.kind == "external_button" then
			button_text = self:getSmallMenuCustomLabel(action_id) or button_text
		end
		table.insert(actions, {
			text = button_text,
			callback = function()
				plugin:runSmallMenuAction(
					action_id, dict_self, word, review_word,
					dict_close_callback, review_definition, results, boxes)
			end,
		})
	end

	for _, action_id in ipairs(self:getSmallMenuButtonIds()) do
		add_action(action_id)
	end

	if #actions == 0 then
		return false
	end

	local popup = FloatingActionMenu:new({
		plugin = plugin,
		anchor_top = not shouldAnchorTop(boxes),
		boxes = boxes,
		popup_position_mode = plugin:getPopupPositionMode(),
		actions = actions,
		-- Same visual configuration the dictionary card itself reads --
		-- border thickness/color, font family, font size -- so both stay
		-- perfectly in sync with no separate settings of their own.
		style_id = self:getPopupStyle(),
		border_thickness = self:getPopupBorderThickness(),
		border_color = self:getPopupBorderColor(),
		font_size = self:getPopupFontSize(),
		close_callback = function()
			plugin.action_menu_popup = nil
		end,
	})

	self.action_menu_popup = popup

	pcall(function()
		FloatingDictAnim.animateShow(popup, false)
	end)

	return true
end

-- Dispatches a small-menu button tap to the plugin's existing native-action
-- handlers. Kept as one place so genSmallMenuButtonsMenu's ids and this
-- dispatch never drift apart, and so showFloatingActionMenuForSelection
-- above doesn't need one hardcoded closure per possible action.
--
-- action_id can come from any of the three sources the small menu is built
-- from (see genSmallMenuButtonsMenu): a plain text-button id from ACTIONS
-- (e.g. ACTION_WIKIPEDIA, ACTION_TRANSLATE, ACTION_VOCABULARY,
-- ACTION_SEARCH_BOOK), a small-menu-only id from SMALL_MENU_ACTIONS
-- ("sm_*"), or an external-plugin id ("ext:*"). This function must handle
-- all three -- previously it compared against SMALL_MENU_ACTION_WIKIPEDIA /
-- SMALL_MENU_ACTION_TRANSLATE / SMALL_MENU_ACTION_WORD_REVIEW /
-- SMALL_MENU_ACTION_SEARCH_BOOK constants which were never defined
-- anywhere (nil), so every one of those branches was dead code and the
-- small menu's Wikipedia/Translate/Save/Search taps silently did nothing
-- (the small menu just closed and the underlying dictionary popup was left
-- in a stale, half-active state -- the "stuck small menu" symptom).
function FloatingDictionary:runSmallMenuAction(action_id, dict_self, word, review_word, dict_close_callback, review_definition, results, boxes)
	-- Wikipedia / Translate need a working connection, same as runAction
	-- above: don't close the small action menu until NetworkMgr:runWhenOnline
	-- confirms we're actually online, so declining the "connect to wifi?"
	-- prompt leaves the menu open instead of vanishing with nothing to show.
	if action_id == ACTION_WIKIPEDIA then
		local NetworkMgr = require("ui/network/manager")
		NetworkMgr:runWhenOnline(function()
			self:closeActionMenu()
			self:lookupWikipedia(dict_self, word, dict_close_callback)
		end)
		return true
	elseif action_id == ACTION_TRANSLATE then
		local NetworkMgr = require("ui/network/manager")
		NetworkMgr:runWhenOnline(function()
			self:closeActionMenu()
			-- Keep the selection/highlight state around: translating
			-- doesn't consume the selection, and the translation viewer is
			-- a separate popup layered on top, same reasoning as the
			-- footer's own ACTION_TRANSLATE handling in runAction.
			self:translateText(word)
		end)
		return true
	end

	-- External buttons registered by other dictionary plugins (ids of the
	-- form "ext:<key>"). Reuses the exact same discoverExternalButtons
	-- source "Other plugins" already uses -- no second detection path.
	if type(action_id) == "string" and action_id:sub(1, 4) == "ext:" then
		local action = self:getActionById(action_id)
		if not action or not action.ext_key then
			self:closeActionMenu()
			return true
		end
		local ext_specs = self:discoverExternalButtons(
			dict_self, word, results and results[1], 1, results, boxes, nil)
		local matched = false
		for _, candidate in ipairs(ext_specs) do
			if self:getExternalButtonKey(candidate) == action.ext_key then
				if self:isAssistantButtonId(candidate.id) then
					self:armAssistantHighlightCleanup(dict_self)
				end
				self:closeActionMenu()
				local ok, err = pcall(candidate.callback)
				if not ok then
					logger.warn("FloatingDictionary: external small-menu button failed:", err)
				end
				matched = true
				break
			end
		end
		if not matched then
			self:closeActionMenu()
		end
		return true
	end

	self:closeActionMenu()

	if action_id == ACTION_HIGHLIGHT then
		-- Do not clear the selection before highlighting -- ReaderHighlight
		-- needs the original selected_text/hold_pos to create the annotation.
		return self:highlightSelection(dict_self, dict_close_callback)
	elseif action_id == SMALL_MENU_ACTION_ADD_NOTE then
		return self:addNoteForSelection(dict_self, dict_close_callback)
	elseif action_id == ACTION_VOCABULARY then
		return self:addSelectionToWordReview(review_word or word, review_definition)
	elseif action_id == ACTION_SEARCH_BOOK then
		self.selection_snapshot = nil
		self:clearOriginalHighlight(dict_self)
		self:clearSelection()
		if dict_close_callback then
			pcall(dict_close_callback)
		end
		return self:showSearchDialog(word)
	end

	return true
end

-- Best-effort "context" for a word about to be saved to Word Review: the
-- sentence-ish snippet of surrounding text it was selected from, so the
-- management screen (wordreview.lua:showManageWordsScreen) can later show
-- the user *where* they saw this word, not just the word itself.
--
-- Relies on self.selection_snapshot already being populated (it always is
-- by the time this runs -- see rememberSelection, called earlier in both
-- the normal single-word lookup flow and showFloatingActionMenuForSelection)
-- for the selection's pos0/pos1, and on the document's own
-- getSelectedWordContext (implemented by both CreDocument/epub and
-- PdfDocument, see credocument.lua/pdfdocument.lua) to fetch the words
-- immediately before/after it. Deliberately word-count-based rather than
-- true sentence-boundary detection, which KOReader only exposes for rolling
-- (epub-like) documents -- this simpler approach works the same way for
-- every document type the dictionary itself supports.
--
-- Returns a plain trimmed string, or nil if no context could be captured
-- (no live selection position, unsupported document type, or the lookup
-- failed for any reason) -- callers must treat a missing context as normal,
-- not as an error, since plenty of legitimate saves (e.g. a fallback/typed
-- lookup with no real text selection behind it) have none to give.

-- Trims `text` (the words immediately BEFORE the selected word) down to
-- everything from the start of its sentence onward: the text following the
-- LAST ". " + uppercase-letter boundary found in it. Returns `text`
-- unchanged if no such boundary exists (best available fragment).
local function trimContextToSentenceStart(text)
	if not text or text == "" then
		return text
	end
	local last_boundary
	local search_from = 1
	while true do
		local start_idx, end_idx = text:find("%.%s+%u", search_from)
		if not start_idx then
			break
		end
		last_boundary = end_idx
		search_from = end_idx + 1
	end
	if last_boundary then
		return text:sub(last_boundary)
	end
	return text
end

-- Trims `text` (the words immediately AFTER the selected word) down to
-- everything up to and including the FIRST sentence-ending "." found in it.
-- Returns `text` unchanged if no such "." exists (best available fragment).
local function trimContextToSentenceEnd(text)
	if not text or text == "" then
		return text
	end
	local dot_idx = text:find("%.")
	if dot_idx then
		return text:sub(1, dot_idx)
	end
	return text
end

function FloatingDictionary:getSelectionContext(word)
	local snapshot = self.selection_snapshot
	local selected_text = snapshot and snapshot.selected_text
	if not selected_text or not selected_text.pos0 or not selected_text.pos1 then
		return nil
	end

	local document = self.ui and self.ui.document
	if not document or type(document.getSelectedWordContext) ~= "function" then
		return nil
	end

	local ok, prev_context, next_context = pcall(function()
		return document:getSelectedWordContext(
			word, WORD_REVIEW_CONTEXT_SEARCH_WORDS, selected_text.pos0, selected_text.pos1, true)
	end)
	if not ok then
		return nil
	end

	prev_context = trim(prev_context or "")
	next_context = trim(next_context or "")

	prev_context = trim(trimContextToSentenceStart(prev_context))
	next_context = trim(trimContextToSentenceEnd(next_context))

	local parts = {}
	if prev_context ~= "" then table.insert(parts, prev_context) end
	table.insert(parts, word)
	if next_context ~= "" then table.insert(parts, next_context) end

	-- Collapse whatever whitespace/line-break runs crengine/mupdf may have
	-- left in the extracted text (they're not meant to be word-wrapped
	-- prose at this point, just concatenated fragments).
	local context = table.concat(parts, " "):gsub("%s+", " ")
	context = trim(context)
	if context == "" then
		return nil
	end

	if #context > WORD_REVIEW_CONTEXT_MAX_CHARS then
		context = context:sub(1, WORD_REVIEW_CONTEXT_MAX_CHARS) .. "…"
	end

	return context
end

-- Manually saves one word, sending it to this book's Word Review list (see
-- wordreview.lua), the Vocabulary Builder plugin's own database (see
-- mirrorWordToVocabBuilder), or both, according to the user's configured
-- save destination (see FloatingDictionary:getSaveDestination above -- set
-- only via the settings menu, e.g. WordReview:genMenu's "Save destination"
-- entry, never asked interactively here). This is the ONLY save action
-- exposed anywhere in the UI (small menu's "Save" button, footer's "Save
-- for review" button); which store(s) it actually reaches depends solely on
-- that setting.
--
-- Deliberately does not clear the selection/highlight or invoke
-- dict_close_callback: saving a word is a lightweight, non-destructive tag
-- that shouldn't end the current lookup session.
function FloatingDictionary:addSelectionToWordReview(word, definition_hint)
	word = trim(word or "")
	if word == "" then
		return self:notify(_("Nothing to save."))
	end

	local destination = self:getSaveDestination()
	local want_word_review = destination ~= SAVE_DESTINATION_VOCAB_BUILDER
	local want_vocab_builder = destination ~= SAVE_DESTINATION_WORD_REVIEW

	-- Best-effort: a failure to capture context must never block saving the
	-- word itself, so this is deliberately its own pcall, separate from the
	-- recordLookup one below.
	local ok_context, context = pcall(function()
		return self:getSelectionContext(word)
	end)
	if not ok_context then
		context = nil
	end

	local saved_to_word_review = false
	if want_word_review then
		local ok, err = pcall(function()
			WordReview:recordLookup(self, word, context)
		end)
		if ok then
			saved_to_word_review = true
		else
			logger.warn("FloatingDictionary: addSelectionToWordReview failed:", err)
		end
	end

	-- Mirror into Vocabulary Builder, silently: best-effort and purely
	-- additive, so an absent/failing vocab builder plugin never turns a
	-- successful Word Review save into an error for the user.
	local saved_to_vocab_builder = false
	if want_vocab_builder then
		saved_to_vocab_builder = self:mirrorWordToVocabBuilder(word)
	end

	if not saved_to_word_review and not saved_to_vocab_builder then
		return self:notify(_("Could not save word for review."))
	end

	-- A single combined notification, worded to match exactly what landed
	-- where, since from the user's point of view this is one save action.
	if saved_to_word_review and saved_to_vocab_builder then
		return self:notify(T(_("Added \"%1\" to Word Review and Vocabulary Builder."), word))
	elseif saved_to_vocab_builder then
		return self:notify(T(_("Added \"%1\" to Vocabulary Builder."), word))
	end

	return self:notify(T(_("Added \"%1\" to Word Review."), word))
end

-- "Add Note" counterpart to the existing highlightSelection above: restores
-- the snapshotted selection and calls straight into KOReader's own
-- ReaderHighlight:addNote, exactly the same native entry point the stock
-- "Highlight / Add Note / Search" prompt itself uses for its own "Add Note"
-- option, so note-taking behaves identically (same edit dialog, same
-- storage) whether it was reached from there or from this card.
function FloatingDictionary:addNoteForSelection(dict_self, dict_close_callback)
	local highlight = self:restoreSelection(dict_self)

	if not highlight then
		return self:notify(_("No selection to annotate."))
	end

	if not highlight.selected_text
		and highlight.hold_pos
		and type(highlight.highlightFromHoldPos) == "function" then
		pcall(function()
			highlight:highlightFromHoldPos()
		end)
	end

	if not (highlight.selected_text and highlight.selected_text.pos0 and highlight.selected_text.pos1) then
		return self:notify(_("No selection to annotate."))
	end

	if type(highlight.addNote) ~= "function" then
		return self:notify(_("No selection to annotate."))
	end

	-- Deferred by a tick, same as highlightSelection/lookupWikipedia
	-- elsewhere in this file: addNote paints its own dialog, and calling it
	-- synchronously from inside the showDict callstack (itself invoked from
	-- deep inside the document engine's own event handling) can otherwise
	-- race with KOReader's own hold-release cleanup.
	UIManager:scheduleIn(0.05, function()
		local ok, err = pcall(function()
			highlight:addNote()
		end)

		self.selection_snapshot = nil
		if dict_close_callback then
			pcall(dict_close_callback)
		end

		if not ok then
			logger.warn("FloatingDictionary: addNoteForSelection failed:", err)
		end
	end)

	return true
end

function FloatingDictionary:beginNativeDictionaryPopup(dict_close_callback)
	self.native_dict_popup_count = (self.native_dict_popup_count or 0) + 1
	self.native_dict_popup_active = true

	local plugin = self
	local closed = false

	return function(...)
		if not closed then
			closed = true
			plugin.native_dict_popup_count = math.max(0, (plugin.native_dict_popup_count or 1) - 1)
			plugin.native_dict_popup_active = plugin.native_dict_popup_count > 0
		end

		if dict_close_callback then
			return dict_close_callback(...)
		end
	end
end

function FloatingDictionary:resetNativeDictionaryPopupGuard()
	self.native_dict_popup_count = 0
	self.native_dict_popup_active = false
end

function FloatingDictionary:showOriginalDictionaryPopup(dict_self, word, results, boxes, link, dict_close_callback)
	if not self.original_showDict then
		return true
	end

	self.opening_original_popup = true
	local wrapped_close_callback = self:beginNativeDictionaryPopup(dict_close_callback)

	local ok, err = pcall(function()
		self.original_showDict(dict_self, word, results, boxes, link, wrapped_close_callback)
	end)

	self.opening_original_popup = false

	if not ok then
		self:resetNativeDictionaryPopupGuard()
		logger.warn("FloatingDictionary: failed to open original dictionary popup:", err)
	end

	return true
end

-- Reader interactions --------------------------------------------------------

function FloatingDictionary:clearOriginalHighlight(dict_self)
	local highlight = dict_self and dict_self.highlight
	if not highlight then
		return
	end

	local ok, clear_id = pcall(function()
		return highlight:getClearId()
	end)

	if ok and clear_id then
		pcall(function()
			highlight:clear(clear_id)
		end)
	else
		pcall(function()
			highlight:clear()
		end)
	end

	dict_self.highlight = nil
end

function FloatingDictionary:clearSelection()
	if self.ui and self.ui.handleEvent then
		pcall(function()
			self.ui:handleEvent(Event:new("ClearSelection"))
		end)
	end
end

function FloatingDictionary:getInterfaceFontSize()
	return Screen:scaleBySize(self:getPopupFontSize())
end

function FloatingDictionary:getSearchText(word, result)
	result = result or {}
	local text = word or result.word or ""

	if type(text) == "table" then
		text = text.text or text.word or ""
	end

	text = tostring(text or "")

	if util and util.stripPunctuation then
		local ok, stripped = pcall(function()
			return util.stripPunctuation(text)
		end)

		if ok and stripped and stripped ~= "" then
			text = stripped
		end
	end

	return trim(text)
end

function FloatingDictionary:showSearchDialog(search_text)
	search_text = trim(search_text)
	if search_text == "" then
		return true
	end

	local function openSearchInput()
		if self.ui and self.ui.search and type(self.ui.search.onShowFulltextSearchInput) == "function" then
			local ok, err = pcall(function()
				self.ui.search:onShowFulltextSearchInput(search_text)
			end)
			if ok then
				return true
			end
			logger.warn("FloatingDictionary: direct search input failed:", err)
		end

		if self.ui and self.ui.handleEvent then
			local ok, err = pcall(function()
				self.ui:handleEvent(Event:new("ShowFulltextSearchInput", search_text))
			end)
			if ok then
				return true
			end
			logger.warn("FloatingDictionary: search input event failed:", err)
		end

		if self.ui and self.ui.search and type(self.ui.search.searchText) == "function" then
			local ok, err = pcall(function()
				self.ui.search:searchText(search_text)
			end)
			if ok then
				return true
			end
			logger.warn("FloatingDictionary: direct search execution failed:", err)
		end

		if self.ui and self.ui.handleEvent then
			local ok, err = pcall(function()
				self.ui:handleEvent(Event:new("ShowSearchDialog", search_text, 0, false, true))
			end)
			if not ok then
				logger.warn("FloatingDictionary: search dialog fallback failed:", err)
			end
		end

		return true
	end

	local ok = pcall(function()
		UIManager:scheduleIn(0.05, openSearchInput)
	end)

	if not ok then
		openSearchInput()
	end

	return true
end


function FloatingDictionary:getActiveHighlight(dict_self)
	-- Depending on the KOReader path that opened the dictionary, the active
	-- ReaderHighlight instance may be stored on ReaderDictionary or only on
	-- the reader UI. Prefer an instance that still has a live selection.
	local candidates = {}
	if dict_self and dict_self.highlight then
		table.insert(candidates, dict_self.highlight)
	end
	if self.ui and self.ui.highlight then
		table.insert(candidates, self.ui.highlight)
	end
	if dict_self and dict_self.ui and dict_self.ui.highlight then
		table.insert(candidates, dict_self.ui.highlight)
	end

	local fallback
	for _, highlight in ipairs(candidates) do
		if highlight then
			if highlight.selected_text or highlight.hold_pos then
				return highlight
			end

			if not fallback
				and (type(highlight.showHighlightPrompt) == "function"
					or type(highlight.lookupWikipedia) == "function") then
				fallback = highlight
			end
		end
	end

	return fallback
end

function FloatingDictionary:rememberSelection(dict_self)
	local highlight = self:getActiveHighlight(dict_self)
	if not highlight then
		self.selection_snapshot = nil
		return nil
	end

	-- In the dictionary-on-single-word flow, KOReader may later clear the
	-- live selection when the dictionary lookup UI is dismissed. Store a copy
	-- now so the configurable Highlight action can restore it when pressed.
	if not highlight.selected_text
		and highlight.hold_pos
		and type(highlight.highlightFromHoldPos) == "function" then
		pcall(function()
			highlight:highlightFromHoldPos()
		end)
	end

	self.selection_snapshot = {
		highlight = highlight,
		selected_text = copyTable(highlight.selected_text),
		hold_pos = copyTable(highlight.hold_pos),
		selected_link = copyTable(highlight.selected_link),
		is_word_selection = highlight.is_word_selection,
	}

	return self.selection_snapshot
end

function FloatingDictionary:restoreSelection(dict_self)
	local snapshot = self.selection_snapshot
	local highlight = snapshot and snapshot.highlight or self:getActiveHighlight(dict_self)

	if not highlight then
		return nil
	end

	if snapshot then
		if snapshot.selected_text then
			highlight.selected_text = copyTable(snapshot.selected_text)
		end
		if snapshot.hold_pos then
			highlight.hold_pos = copyTable(snapshot.hold_pos)
		end
		if snapshot.selected_link then
			highlight.selected_link = copyTable(snapshot.selected_link)
		end

		-- The original lookup may have been a single-word dictionary lookup.
		-- For the highlight action we need to treat the restored selection as a
		-- highlightable text selection, not as another dictionary lookup trigger.
		highlight.is_word_selection = false
	end

	if not highlight.selected_text
		and highlight.hold_pos
		and type(highlight.highlightFromHoldPos) == "function" then
		pcall(function()
			highlight:highlightFromHoldPos()
		end)
	end

	return highlight
end

function FloatingDictionary:hasHighlightSelection(highlight)
	return highlight and (highlight.selected_text or highlight.hold_pos) ~= nil
end

function FloatingDictionary:notify(message)
	UIManager:show(Notification:new({ text = message }))
	return true
end

function FloatingDictionary:highlightSelection(dict_self, dict_close_callback)
	local highlight = self:restoreSelection(dict_self)

	if not highlight then
		return self:notify(_("No selection to highlight."))
	end

	if not highlight.selected_text
		and highlight.hold_pos
		and type(highlight.highlightFromHoldPos) == "function" then
		pcall(function()
			highlight:highlightFromHoldPos()
		end)
	end

	if not (highlight.selected_text and highlight.selected_text.pos0 and highlight.selected_text.pos1) then
		return self:notify(_("No selection to highlight."))
	end

	UIManager:scheduleIn(0.05, function()
		local ok, err = pcall(function()
			if type(highlight.showHighlightPrompt) == "function" then
				highlight:showHighlightPrompt(function(...)
					self.selection_snapshot = nil
					if dict_close_callback then
						pcall(dict_close_callback, ...)
					end
				end)
			elseif type(highlight.saveHighlight) == "function" then
				local index = highlight:saveHighlight(true)
				if type(highlight.clear) == "function" then
					highlight:clear()
				end
				self.selection_snapshot = nil
				if dict_close_callback then
					pcall(dict_close_callback, index)
				end
			end
		end)

		if not ok then
			logger.warn("FloatingDictionary: highlight action failed:", err)
		end
	end)

	return true
end

-- Hands the current selection over to KOReader's Wikipedia lookup, then ends
-- this plugin's lookup session (issue #19).
function FloatingDictionary:lookupWikipedia(dict_self, search_text, dict_close_callback)
	local highlight = self:restoreSelection(dict_self)

	-- Guard so this only runs once: fireLookupEvent's own close_callback and
	-- the "couldn't even fire the lookup" fallback below could otherwise both
	-- call it.
	local ended = false
	local function endLookupSession()
		if ended then
			return
		end
		ended = true
		self.selection_snapshot = nil
		-- Both calls are idempotent: dict_self.highlight and `highlight`
		-- are normally the same ReaderHighlight instance.
		self:clearOriginalHighlight(dict_self)
		if highlight and type(highlight.clear) == "function" then
			pcall(function()
				highlight:clear()
			end)
		end
		self:clearSelection()
		if dict_close_callback then
			pcall(dict_close_callback)
		end
	end

	-- Fires the same "LookupWikipedia" event KOReader's own DictQuickLookup
	-- fires (word, is_sane, box, get_fullpage, forced_lang, dict_close_callback)
	-- -- crucially with our own close callback threaded through as the 6th
	-- argument, instead of calling ReaderHighlight:lookupWikipedia() (which
	-- has no close_callback parameter at all) or firing the event with just
	-- a word. ReaderWikipedia only calls that callback once the Wikipedia
	-- popup itself is closed by the user, so the highlight/selection now
	-- stays until then instead of being cleared the instant Wikipedia opens
	-- -- fixes github issue #19 (word still highlighted after closing
	-- Wikipedia, and a stray new floating dictionary popup on top of it).
	local function fireLookupEvent(word, box)
		word = trim(word)
		if word == "" or not (self.ui and self.ui.handleEvent) then
			return false
		end
		self.ui:handleEvent(Event:new("LookupWikipedia", word, false, box, false, nil, endLookupSession))
		return true
	end

	if highlight and self:hasHighlightSelection(highlight) then
		if not highlight.selected_text
			and highlight.hold_pos
			and type(highlight.highlightFromHoldPos) == "function" then
			pcall(function()
				highlight:highlightFromHoldPos()
			end)
		end

		local selected = highlight.selected_text
		local word = selected and selected.text or search_text
		if type(word) == "string" then
			word = util.cleanupSelectedText(word)
		end
		local box = selected and selected.sboxes

		if fireLookupEvent(word, box) then
			return true
		end
		-- Couldn't build a query from the restored selection; fall through to
		-- the plain search_text path below.
	end

	if fireLookupEvent(search_text, nil) then
		return true
	end

	endLookupSession()
	return self:notify(_("No selection to look up."))
end

-- Translates the looked-up word/phrase using KOReader's own built-in
-- translator (frontend/ui/translator.lua). This is a core module present in
-- every KOReader install -- not a separate plugin file -- so there is
-- nothing extra to import: it already knows the user's configured source/
-- target languages (Settings > Dictionary/Translation > Translate settings,
-- the same menu the stock "Translate" button in the original dictionary
-- popup uses), and shows its results in KOReader's own translation viewer
-- popup layered on top of this one.
function FloatingDictionary:translateText(search_text)
	search_text = trim(search_text)
	if search_text == "" then
		return self:notify(_("No text to translate."))
	end

	local ok, err = pcall(function()
		local Translator = require("ui/translator")
		-- (text, detailed_view, source_lang, target_lang, from_highlight, index)
		-- Leaving source/target nil makes it fall back to the user's saved
		-- translator_from_language / translator_to_language settings.
		Translator:showTranslation(search_text, true, nil, nil, false)
	end)

	if not ok then
		logger.warn("FloatingDictionary: translate action failed:", err)
		return self:notify(_("Could not translate this word."))
	end

	return true
end

-- Best-effort discovery of buttons that other installed plugins would add to
-- the *original* dictionary popup via KOReader's "DictButtonsReady" event
-- (the same core event plugins/vocabbuilder.koplugin and xray.koplugin use;
-- see frontend/ui/widget/dictquicklookup.lua, where the real DictQuickLookup
-- fires: self.ui:handleEvent(Event:new("DictButtonsReady", self, buttons))
-- with `self` being the fully-built popup widget itself).
--
-- Since we never construct the real popup, we fire this event ourselves with
-- a stand-in object that mirrors the *real* field set DictQuickLookup has at
-- that point in its lifecycle:
--   - word          : original lookup word (set by ReaderDictionary:showDict)
--   - lookupword    : headword of the *currently shown* result
--                      (real code: self.lookupword = self.results[index].word)
--   - dictionary    : name of the currently shown dictionary
--                      (real code: self.dictionary = self.results[index].dict)
--   - lang          : language of the currently shown result
--   - dict_index    : index of the currently shown result
--   - ui/highlight/dialog/results/word_boxes/selected_link/is_wiki
--                    : same fields ReaderDictionary:showDict passes into
--                      DictQuickLookup:new{...}
-- Any handler reaching for a field we still don't provide fails silently
-- (caught below) instead of crashing the reader.
-- include_hidden = true is used by the settings menu: returns every button
-- regardless of the show/hide choices (and ignores show_func), so each can be
-- toggled individually.
function FloatingDictionary:discoverExternalButtons(dict_self, word, result, result_index, results, boxes, link, include_hidden)
	if not include_hidden and not self:isShowExternalButtonsEnabled() then
		return {}
	end

	if not (self.ui and self.ui.handleEvent) then
		return {}
	end

	result = result or {}

	-- Harmless stand-in for the real ButtonTable widget. Covers third-party
	-- callbacks that poke at self.button_table (e.g. to refresh a button's
	-- label) without crashing them.
	local dummy_button = {
		setText = function() end,
		refresh = function() end,
		enable = function() end,
		disable = function() end,
	}
	local fake_button_table = {
		button_by_id = {},
		getButtonById = function() return dummy_button end,
	}

	local fake_popup = {
		ui = self.ui,
		dialog = dict_self and dict_self.dialog,
		highlight = dict_self and dict_self.highlight,

		word = word,
		lookupword = result.word or word,
		results = results,
		word_boxes = boxes,
		selected_link = link,
		is_wiki = false,

		dict_index = result_index or 1,
		dictionary = result.dict,
		lang = result.lang,

		button_table = fake_button_table,

		-- Dummy close methods, mirroring the no-op button_table stand-in
		-- above: some plugin callbacks (via either registration path) poke
		-- at the popup's own close/onClose/closeWidget after acting, and
		-- fake_popup never gets shown or torn down for real.
		close = function() end,
		onClose = function() end,
		closeWidget = function() end,
	}

	local discovered = {}
	local seen_ids = {}

	-- 1. Harvest buttons registered via the modern addToDictButtons API
	-- (e.g. X-Ray on newer KOReader versions). Iterated in a stable
	-- (sorted) order since pairs() over a plain table has no guaranteed
	-- order, so button placement doesn't shuffle between lookups.
	--
	-- KOReader instantiates plugins in alphabetical path order, so plugins
	-- sorted before this one (e.g. assistant.koplugin) call
	-- addToDictButtons *before* our wrapper is installed and are never seen
	-- by it. ReaderDictionary keeps every registered spec in _dict_buttons
	-- (this is what the native popup reads), so read that table directly
	-- and use the wrapper's table only as a fallback.
	local modern_specs = {}
	for id, spec in pairs(modern_plugin_buttons_shared) do
		modern_specs[id] = spec
	end
	local native_specs = self.ui and self.ui.dictionary and self.ui.dictionary._dict_buttons
	if type(native_specs) == "table" then
		for id, spec in pairs(native_specs) do
			if type(spec) == "table" then
				modern_specs[id] = spec
			end
		end
	end

	local modern_ids = {}
	for id in pairs(modern_specs) do
		table.insert(modern_ids, id)
	end
	table.sort(modern_ids)

	for _, id in ipairs(modern_ids) do
		local spec = modern_specs[id]

		local should_show = true
		if not include_hidden and type(spec.show_func) == "function" then
			local ok_show, res = pcall(spec.show_func, fake_popup)
			should_show = ok_show and res
		end

		if should_show
			and spec.id ~= ACTION_VOCABULARY
			and type(spec.callback) == "function" then
			local btn_text = spec.text or "?"
			if type(spec.text_func) == "function" then
				local ok_text, res = pcall(spec.text_func, fake_popup)
				if ok_text and res then
					btn_text = res
				end
			end

			table.insert(discovered, {
				id = spec.id,
				menu_text = spec.menu_text,
				text = btn_text,
				icon = spec.icon,
				callback = function()
					return spec.callback(fake_popup)
				end,
			})
			if spec.id then
				seen_ids[spec.id] = true
			end
		end
	end

	-- 2. Harvest legacy buttons via the "DictButtonsReady" event (e.g.
	-- WordReference, older-style plugins).
	local button_rows = {}

	local ok, err = pcall(function()
		self.ui:handleEvent(Event:new("DictButtonsReady", fake_popup, button_rows))
	end)

	if not ok then
		logger.warn("FloatingDictionary: DictButtonsReady discovery failed:", err)
		return discovered
	end

	for _, row in ipairs(button_rows) do
		if type(row) == "table" then
			for _, spec in ipairs(row) do
				-- Skip the vocabulary button: we already surface it as a
				-- first-class, icon-capable action above. Also skip any id
				-- already harvested via addToDictButtons above, in case a
				-- plugin registers through both APIs at once.
				if type(spec) == "table"
					and spec.id ~= ACTION_VOCABULARY
					and type(spec.callback) == "function"
					and not (spec.id and seen_ids[spec.id]) then
					table.insert(discovered, spec)
					if spec.id then
						seen_ids[spec.id] = true
					end
				end
			end
		end
	end

	return discovered
end

function FloatingDictionary:runAction(action_id, dict_self, search_text, dict_close_callback, definition_text)
	-- The card that triggered this was already closed by onActionButton;
	-- any cards still stacked underneath it are no longer needed either,
	-- since choosing an action (Highlight, Wikipedia, Search, ...) ends the
	-- whole lookup session. Their own dict_close_callbacks are skipped since
	-- dict_close_callback (this action's own) is about to run instead.
	local function proceed()
		self:closeAllCards(false)

		if action_id == ACTION_HIGHLIGHT then
			-- Do not clear the selection before highlighting. ReaderHighlight
			-- needs the original selected_text/hold_pos to create the
			-- annotation.
			return self:highlightSelection(dict_self, dict_close_callback)
		elseif action_id == ACTION_WIKIPEDIA then
			return self:lookupWikipedia(dict_self, search_text, dict_close_callback)
		elseif action_id == ACTION_VOCABULARY then
			-- "Save for review": records the word in Word Review and, as part
			-- of the same save, mirrors it into Vocabulary Builder when
			-- available, using definition_text (the current dictionary
			-- result's own definition, already HTML-stripped by the caller)
			-- when one was passed in (see addSelectionToWordReview). Keep the
			-- selection/highlight state around: unlike Highlight/Search,
			-- saving doesn't consume the selection.
			local result = self:addSelectionToWordReview(search_text, definition_text)
			return result
		elseif action_id == ACTION_TRANSLATE then
			-- Keep the selection/highlight state around, same reasoning as
			-- ACTION_VOCABULARY: translating doesn't consume the selection,
			-- and the translation viewer is a separate popup layered on top.
			return self:translateText(search_text)
		end

		-- Default: fulltext search in the book.
		self.selection_snapshot = nil
		self:clearOriginalHighlight(dict_self)
		self:clearSelection()
		if dict_close_callback then
			pcall(dict_close_callback)
		end
		return self:showSearchDialog(search_text)
	end

	-- Wikipedia and Translate are the only two actions here that need a
	-- working connection. Gate them behind NetworkMgr:runWhenOnline so the
	-- card (and any cards stacked under it) is only closed once the lookup
	-- can actually happen. If wifi is off and the user says "no" to the
	-- "connect to wifi?" prompt NetworkMgr shows, `proceed` above is simply
	-- never called -- so this card stays open with the word still selected,
	-- instead of closing while leaving the word marked with no dictionary
	-- popup to show for it.
	if action_id == ACTION_WIKIPEDIA or action_id == ACTION_TRANSLATE then
		local NetworkMgr = require("ui/network/manager")
		NetworkMgr:runWhenOnline(proceed)
		return true
	end

	return proceed()
end

-- Extracts a short "quick translation" string out of a translation
-- dictionary's (usually HTML) definition, for display as
-- "word &#8594; translation" next to the headword. Tries a few structural
-- patterns common in bilingual sdcv dictionaries before falling back to
-- just taking the first line of plain text.
function FloatingDictionary:extractPrimaryTranslation(definition)
	if not definition or definition == "" then
		return ""
	end

	-- 1. Strip <font class="grammar">...</font>-style tags and similar.
	local clean_html = definition:gsub("<font[^>]*>.-</font>", "")

	-- 2. First try inside <li><div>...</div></li> list items.
	for match in clean_html:gmatch("<li>%s*<div[^>]*>%s*([^<]+)%s*</div>%s*</li>") do
		local trimmed = match:match("^%s*(.-)%s*$")
		if trimmed and #trimmed > 0 then
			return trimmed
		end
	end

	-- 3. Then try plain <div>...</div> blocks.
	for match in clean_html:gmatch("<div[^>]*>%s*([^<]+)%s*</div>") do
		local trimmed = match:match("^%s*(.-)%s*$")
		if trimmed and #trimmed > 0 then
			return trimmed
		end
	end

	-- 4. Fallback: first line of the plain-text definition.
	local plain_text = definition:gsub("<[^>]+>", ""):match("^%s*(.-)%s*$")
	if plain_text and #plain_text > 0 then
		local first_line = plain_text:match("([^\r\n]+)")
		if first_line then
			return first_line:match("^%s*(.-)%s*$")
		end
		return plain_text
	end

	return ""
end

-- Translation-dictionary auto-detection -----------------------------------
-- Independent from the definition dictionaries already used for the card
-- body: this automatically decides which installed sdcv dictionary(ies)
-- are queried for the short "word -> translation" quick preview next to
-- the headword, based purely on the detected language of the looked-up
-- word -- no user configuration involved (see below).

-- Language auto-detection ------------------------------------------------
-- The plugin no longer asks the user to pick translation dictionaries by
-- hand. Instead it guesses the looked-up word's language from its own
-- spelling, then automatically figures out which installed dictionaries are
-- "translation dictionaries" (bilingual, e.g. an English->Spanish sdcv
-- dictionary) and prioritizes the ones matching the detected language pair.
-- This is designed to scale to more languages later without any settings
-- UI: adding a new language just means adding its detection rule and
-- dictionary-name hints below.

-- Small per-language detection rules. Each entry provides:
--   code       ISO-ish short code used internally (also often what shows up
--              in dictionary names, e.g. "es-en", "EN-ES", "spa-eng").
--   chars      a UTF-8 byte-class matching characters distinctive of this
--              language (accented letters, special punctuation, etc.).
--   words      common short function words/particles for this language.
--   endings    common word endings for this language.
--   names      extra name fragments/aliases used to recognize this language
--              in dictionary booknames (ISO 639-1/639-2 codes, English and
--              native language names, etc.).
local LANGUAGE_RULES = {
	{
		code = "es",
		chars = "[\xC3\xA1\xC3\xA9\xC3\xAD\xC3\xB3\xC3\xBA\xC3\xB1\xC2\xBF\xC2\xA1]", -- á é í ó ú ñ ¿ ¡
		words = { "^el ", "^la ", "^los ", "^las ", "^un ", "^una ", "^de ", "^que " },
		endings = { "ci\xC3\xB3n$", "mente$", "^ll" },
		names = { "es", "spa", "spanish", "espa\xC3\xB1ol", "castellano" },
	},
	{
		code = "en",
		chars = nil,
		words = { "^the ", "^an? ", "^of " },
		endings = { "ing$", "tion$", "ly$" },
		names = { "en", "eng", "english", "ingl\xC3\xA9s" },
	},
}

local DEFAULT_LANGUAGE = "en"

-- Rough heuristic to guess a looked-up word/phrase's language, purely from
-- its own spelling -- no book metadata involved. Falls back to
-- DEFAULT_LANGUAGE when nothing distinctive is found, since sdcv will
-- simply return no_result if that guess is wrong and nothing gets shown.
function FloatingDictionary:guessWordLanguage(word)
	word = tostring(word or ""):lower()
	if word == "" then
		return DEFAULT_LANGUAGE
	end

	for _, rule in ipairs(LANGUAGE_RULES) do
		if rule.chars and word:find(rule.chars) then
			return rule.code
		end
	end

	for _, rule in ipairs(LANGUAGE_RULES) do
		for _, pattern in ipairs(rule.words or {}) do
			if word:find(pattern) then
				return rule.code
			end
		end
		for _, pattern in ipairs(rule.endings or {}) do
			if word:find(pattern) then
				return rule.code
			end
		end
	end

	return DEFAULT_LANGUAGE
end

-- Tries to recognize a language code/name fragment inside an installed
-- dictionary's display name (e.g. "English-Spanish", "es-en Diccionario",
-- "Spanish Translation Dictionary"). Returns the LANGUAGE_RULES code, or
-- nil if nothing recognizable was found.
local function findLanguageInDictName(lower_name, rule)
	for _, alias in ipairs(rule.names or {}) do
		-- Match as a whole "word" (surrounded by non-letters or string
		-- edges) so e.g. "es" doesn't match inside "best" or "testing".
		if lower_name:find("%f[%a]" .. alias .. "%f[%A]") then
			return true
		end
	end
	return false
end

-- Heuristically decides whether an installed dictionary looks like a
-- bilingual "translation dictionary" (as opposed to a monolingual
-- definitions dictionary), and if so, which language(s) it connects.
-- A dictionary counts as a translation dictionary when its name mentions
-- two different known languages (e.g. "English-Spanish"), or the word
-- "translation"/"traducci\xC3\xB3n" together with at least one known language.
local function classifyDictionaryName(dict_name)
	local lower_name = tostring(dict_name or ""):lower()
	local matched_codes = {}

	for _, rule in ipairs(LANGUAGE_RULES) do
		if findLanguageInDictName(lower_name, rule) then
			table.insert(matched_codes, rule.code)
		end
	end

	local mentions_translation = lower_name:find("translat")
		or lower_name:find("traducc")
		or lower_name:find("traduc")

	local is_translation_dict = (#matched_codes >= 2) or (mentions_translation and #matched_codes >= 1)

	return is_translation_dict, matched_codes
end

-- Scans installed dictionaries and automatically builds the list to query
-- for the quick "word -> translation" preview: every installed dictionary
-- that looks like a translation dictionary (see classifyDictionaryName)
-- and is relevant to the detected source language, ordered so the best
-- language match comes first. No user configuration involved.
function FloatingDictionary:getTranslationDictionaries(word)
	local source_lang = self:guessWordLanguage(word)
	local installed = self:getInstalledDictionaryNames()

	local matching = {}
	local other_translation = {}

	for _, dict_name in ipairs(installed) do
		local is_translation_dict, matched_codes = classifyDictionaryName(dict_name)
		if is_translation_dict then
			local matches_source = false
			for _, code in ipairs(matched_codes) do
				if code == source_lang then
					matches_source = true
					break
				end
			end
			if matches_source then
				table.insert(matching, dict_name)
			else
				table.insert(other_translation, dict_name)
			end
		end
	end

	-- Dictionaries matching the detected source language first, then any
	-- other translation dictionaries as a fallback (e.g. only one
	-- translation dictionary is installed and the language guess was off).
	local ordered = {}
	for _, name in ipairs(matching) do
		table.insert(ordered, name)
	end
	for _, name in ipairs(other_translation) do
		table.insert(ordered, name)
	end

	return ordered
end

-- Scans the StarDict data directories (same layout ReaderDictionary uses)
-- for installed dictionaries' display names, so the settings menu can list
-- them as checkable options without the user typing anything by hand.
function FloatingDictionary:getInstalledDictionaryNames()
	local names = {}
	local seen = {}

	if self.ui and self.ui.dictionary and self.ui.dictionary.enabled_dict_names then
		for _, name in ipairs(self.ui.dictionary.enabled_dict_names) do
			if not seen[name] then
				table.insert(names, name)
				seen[name] = true
			end
		end
	end

	local data_dir = (self.ui and self.ui.dictionary and self.ui.dictionary.data_dir)
		or (G_defaults and G_defaults:readSetting("STARDICT_DATA_DIR"))
		or (os.getenv("STARDICT_DATA_DIR"))
		or (DataStorage:getDataDir() .. "/data/dict")

	local function scanDir(path)
		local ok, iter, dir_obj = pcall(lfs.dir, path)
		if ok then
			for name in iter, dir_obj do
				if name ~= "." and name ~= ".." and name ~= "res" then
					local fullpath = path .. "/" .. name
					local attr = lfs.attributes(fullpath)
					if attr and attr.mode == "directory" then
						scanDir(fullpath)
					elseif attr and attr.mode == "file" and fullpath:match("%.ifo$") then
						local f = io.open(fullpath, "r")
						if f then
							local content = f:read("*all")
							f:close()
							local dictname = content:match("\nbookname=(.-)\r?\n") or content:match("^bookname=(.-)\r?\n")
							if dictname and not seen[dictname] then
								table.insert(names, dictname)
								seen[dictname] = true
							end
						end
					end
				end
			end
		end
	end

	scanDir(data_dir)
	scanDir(data_dir .. "_ext")
	table.sort(names)
	return names
end

-- Runs an sdcv lookup restricted to `dictionary_list`, returning the first
-- non-empty result. Compares dictionary names trimmed (not exact-string)
-- since sdcv's own res.dict can differ slightly from the .ifo bookname
-- shown in the settings menu; if nothing matches by name, falls back to the
-- first real result anyway, since sdcv was already restricted to this list.
function FloatingDictionary:lookupInDictionaryList(word, dictionary_list)
	if not word or word == "" or type(dictionary_list) ~= "table" or #dictionary_list == 0 then
		return nil
	end

	local dict_inst = self.ui and self.ui.dictionary
	if not dict_inst or not dict_inst.startSdcv then
		return nil
	end

	local saved_msg = dict_inst.lookup_progress_msg
	dict_inst.lookup_progress_msg = nil

	local ok, results = pcall(function()
		return dict_inst:startSdcv(word, dictionary_list, false)
	end)

	dict_inst.lookup_progress_msg = saved_msg

	if not ok or not results or type(results) ~= "table" or #results == 0 then
		return nil
	end

	for _, wanted_dict in ipairs(dictionary_list) do
		local wanted_trimmed = trim(wanted_dict)
		for _, res in ipairs(results) do
			local definition = tostring(res.definition or ""):match("^%s*(.-)%s*$")
			if trim(res.dict or "") == wanted_trimmed and not res.no_result and definition ~= "" then
				return res
			end
		end
	end

	for _, res in ipairs(results) do
		local definition = tostring(res.definition or ""):match("^%s*(.-)%s*$")
		if not res.no_result and definition ~= "" then
			return res
		end
	end

	return nil
end

-- Preview construction -------------------------------------------------------

function FloatingDictionary:buildPreviewPayload(word, result, result_index, result_count)
	result = result or {}

	-- Match the popup's typeface to whatever font the currently open book
	-- is using, instead of a fixed UI font (same approach as xray_ui.lua) —
	-- unless the user picked an explicit override in the Font tab, which
	-- always wins.
	local doc_font_family = self:getFontFamilyOverride() or getDocFontFamily(self)
	local popup_font_size = self:getPopupFontSize()
	-- The chosen popup font size also scales the footer buttons (icon size,
	-- row height, and text-fallback font) by the same ratio as the text, so
	-- the whole preview grows/shrinks together instead of the buttons
	-- staying a fixed size.
	local button_scale = popup_font_size / UI_FONT_SIZE
	local button_face = getDocFontFace(self, popup_font_size)
	local button_icon_size = Screen:scaleBySize(24 * button_scale)
	local button_row_height = Screen:scaleBySize(46 * button_scale)


	local style_id = self:getPopupStyle()

	local shown_word = truncateHeaderText(result.word or word or _("Dictionary"))
	local dict_name = result.dict or _("Dictionary")
	local definition_html
	local css

	if result.no_result then
		dict_name = _("Dictionary")
		definition_html = "<p>" .. htmlEscape(_("No definition found.")) .. "</p>"
		css = getBaseCss(doc_font_family, style_id)
	elseif hasDictionaryCss(result) then
		definition_html = normalizeDictionaryHtml(result.definition)
		css = getDictionaryPanelCss(result, doc_font_family, style_id)
	else
		definition_html = normalizeFloatingDictionaryHtml(result.definition)
		css = getBaseCss(doc_font_family, style_id)
	end

	-- Kobo's reference popup puts the "word · n/m" counter on the headword's
	-- own line (never appended to the dictionary name), and shows the
	-- dictionary name alone, on its own line, with no counter and no bullet.
	-- Classic keeps its previous behavior (counter appended to dict_name)
	-- unchanged.
	local word_counter_suffix = ""
	if not result.no_result and result_count and result_count > 1 then
		if style_id == POPUP_STYLE_KOBO or style_id == POPUP_STYLE_KINDLE then
			word_counter_suffix = string.format(" \xC2\xB7 %d/%d", result_index or 1, result_count)
		else
			dict_name = string.format("%s · %d/%d", dict_name, result_index or 1, result_count)
		end
	end

	-- The word/dictionary-name/separator HTML fragments are always the same
	-- three pieces regardless of style -- only their *order* differs: Kobo's
	-- reference layout keeps the headword up top but shows the dictionary
	-- name at the very end, after the definition, instead of right below
	-- the word. This is the only style-dependent branch in this function;
	-- shown_word/dict_name/definition_html/css above are computed exactly
	-- once, identically, for every style.
	-- Kindle only: pull the entry's own leading pronunciation (if any) out
	-- of the body so it can be shown next to the headword instead of
	-- repeated inside the definition (see the module-level comment above
	-- normalizeFloatingDictionaryHtml for why this helper lives here,
	-- nested, instead of as a top-level local).
	local pron_text
	if style_id == POPUP_STYLE_KINDLE then
		local function stripTags(fragment)
			local text = tostring(fragment or ""):gsub("<[^>]+>", "")
			text = text:gsub("&nbsp;", " "):gsub("&amp;", "&"):gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&quot;", '"')
			return trim(text)
		end

		local function classListHasPron(classes)
			return tostring(classes or ""):find("%f[%a]pron%f[%A]") ~= nil
		end

		local function extractLeadingPronunciation(html)
			html = tostring(html or "")
			-- Only scans the opening stretch of the entry: the
			-- pronunciation always sits immediately after the headword,
			-- never deep inside the definition, so this can never
			-- accidentally pull a later, unrelated "pron"-classed fragment
			-- (e.g. inside a usage example) out of the body.
			local head = html:sub(1, 400)
			local pos = 1
			while true do
				local tag_s, tag_e, classes = head:find('<span[^>]-class%s*=%s*"([^"]*)"[^>]*>', pos)
				if not tag_s then
					return nil, html
				end
				if classListHasPron(classes) then
					local close_s = head:find("</span>", tag_e + 1, true)
					if not close_s then
						return nil, html
					end
					local close_e = close_s + 6 -- #"</span>" - 1
					local text = stripTags(head:sub(tag_e + 1, close_s - 1))
					if text == "" then
						return nil, html
					end
					local rest = html:sub(1, tag_s - 1) .. html:sub(close_e + 1)
					return text, rest
				end
				pos = tag_e + 1
			end
		end

		pron_text, definition_html = extractLeadingPronunciation(definition_html)
	end

	local word_pron_html = ""
	if pron_text then
		word_pron_html = '<span class="floatingdictionary-word-pron">' .. htmlEscape(pron_text) .. "</span>"
	end

	local word_html
	if (style_id == POPUP_STYLE_KOBO or style_id == POPUP_STYLE_KINDLE) and word_counter_suffix ~= "" then
		word_html = '<div class="floatingdictionary-word">' .. htmlEscape(shown_word) .. word_pron_html
			.. '<span class="floatingdictionary-word-counter">' .. htmlEscape(word_counter_suffix) .. "</span></div>"
	else
		word_html = '<div class="floatingdictionary-word">' .. htmlEscape(shown_word) .. word_pron_html .. "</div>"
	end
	local meta_html = '<div class="floatingdictionary-meta">' .. htmlEscape(dict_name) .. "</div>"
	local separator_html = '<div class="floatingdictionary-separator"></div>'
	-- Kindle only: wrap the (otherwise unstyled, dictionary-supplied)
	-- definition markup in a class the header CSS above can target, so the
	-- "whole body italic, source citation at the very end" look applies no
	-- matter what raw HTML a given dictionary's entry happens to contain.
	local body_html = definition_html
	if style_id == POPUP_STYLE_KINDLE then
		body_html = '<div class="floatingdictionary-body">' .. definition_html .. "</div>"
	end

	local html_body
	if style_id == POPUP_STYLE_KOBO then
		html_body = table.concat({
			word_html,
			separator_html,
			definition_html,
			meta_html,
		}, "\n")
	elseif style_id == POPUP_STYLE_KINDLE then
		html_body = table.concat({
			word_html,
			separator_html,
			body_html,
			meta_html,
		}, "\n")
	else
		html_body = table.concat({
			word_html,
			meta_html,
			separator_html,
			definition_html,
		}, "\n")
	end

	return {
		html_body = html_body,
		css = css,
		html_resource_directory = result.dictionary_resource_directory,
		button_face = button_face,
		button_icon_size = button_icon_size,
		button_row_height = button_row_height,
		style_id = style_id,
	}
end

local function getResultCount(results)
	if type(results) ~= "table" then
		return 0
	end
	return #results
end

-- translation_first (default false) swaps which group leads when
-- rank_map is nil/empty -- currently never set to true by any caller
-- (the old "Language learner" display mode that used to pass true has
-- been removed). Kept as a parameter purely for backward compatibility
-- with the ordering logic below, which still uses it as the tie-break
-- grouping for unranked results.
--
-- rank_map (optional) is the { [dict_name] = rank_number } table built by
-- FloatingDictionary:getDictionaryRankMap(), reflecting the user's manually
-- configured "Dictionary order" (see genDictionaryOrderMenu). When present,
-- it takes priority over the definition/translation split above: results
-- are primarily ordered by ascending rank (lower number = shown first),
-- which works uniformly for definitions, translations, synonyms, antonyms,
-- etymology, conjugations, pronunciation, usage examples, thesauri, or any
-- other dictionary type -- the plugin never needs to know which kind a
-- dictionary is to place it correctly. Any result whose dictionary isn't in
-- rank_map (e.g. getDictionaryRankMap was unavailable, or a dictionary was
-- installed after the map was built) keeps its relative order via the
-- definition/translation fallback grouping, and sorts after every ranked
-- result -- so an incomplete or missing rank_map degrades gracefully to the
-- previous behavior instead of hiding anything.
local function buildPreviewResults(results, translation_first, rank_map)
	local preview_results = {}

	if type(results) ~= "table" then
		return preview_results
	end

	-- Split into "definition" and "translation-looking" dictionary results,
	-- based on the dictionary's own name (classifyDictionaryName): even if
	-- the user has a translation dictionary enabled as a regular KOReader
	-- dictionary (mixed in with normal definition dictionaries), it gets
	-- pushed to the end of the navigable pages instead of interleaved. Used
	-- as the ordering when rank_map is absent, and as the tie-break/fallback
	-- ordering for unranked results when rank_map is present.
	local definition_results = {}
	local translation_results = {}

	-- Ignore no-result placeholders when at least one dictionary has a real
	-- definition. This keeps navigation focused only on usable dictionary hits.
	for index, result in ipairs(results) do
		if result and not result.no_result then
			local entry = { result = result, source_index = index }
			local is_translation_dict = classifyDictionaryName(result.dict)
			if is_translation_dict then
				table.insert(translation_results, entry)
			else
				table.insert(definition_results, entry)
			end
		end
	end

	local first_group = translation_first and translation_results or definition_results
	local second_group = translation_first and definition_results or translation_results

	for _, entry in ipairs(first_group) do
		table.insert(preview_results, entry)
	end
	for _, entry in ipairs(second_group) do
		table.insert(preview_results, entry)
	end

	-- Manual "Dictionary order" takes priority when available: stable-sort
	-- (Lua's table.sort isn't guaranteed stable, so ties are broken by the
	-- fallback position computed above) by ascending rank, unranked results
	-- keep their fallback position and sort after every ranked one.
	if type(rank_map) == "table" and next(rank_map) ~= nil then
		for fallback_pos, entry in ipairs(preview_results) do
			entry.fallback_pos = fallback_pos
			entry.rank = rank_map[entry.result.dict]
		end
		table.sort(preview_results, function(a, b)
			local rank_a = a.rank or math.huge
			local rank_b = b.rank or math.huge
			if rank_a ~= rank_b then
				return rank_a < rank_b
			end
			return a.fallback_pos < b.fallback_pos
		end)
	end

	-- When no dictionary matched, keep a single placeholder preview so the user
	-- can still use the left action or open the original dictionary popup.
	if #preview_results == 0 and results[1] then
		table.insert(preview_results, {
			result = results[1],
			source_index = 1,
		})
	end

	return preview_results
end

-- Resolves the word that Word Review should actually remember for this
-- lookup: not the original text the user selected/tapped in the book (which
-- may be an inflected form -- plural, conjugation, gendered form, etc. --
-- e.g. "sensata"), but the real dictionary entry/headword the popup ends up
-- showing first (e.g. "sensatez"), exactly as buildPreviewResults would
-- order it for the actual popup. This keeps Word Review's later re-lookup
-- pointed at an entry that is guaranteed to exist in the dictionary, instead
-- of the original inflected form the dictionary had to resolve away from.
-- Falls back to the originally looked-up word (getSearchText's own
-- word-or-result.word logic) if, for any reason, no usable preview entry
-- can be determined -- so a lookup is never silently dropped from history.
function FloatingDictionary:getResolvedLookupWord(word, results)
	local ok, preview_results = pcall(
		buildPreviewResults,
		results,
		false,
		self:getDictionaryRankMap()
	)

	if ok and preview_results and preview_results[1] and preview_results[1].result then
		local headword = preview_results[1].result.word
		if headword and tostring(headword) ~= "" then
			return self:getSearchText(headword, preview_results[1].result)
		end
	end

	return self:getSearchText(word, results and results[1])
end

local function normalizeResultIndex(index, count)
	if not count or count <= 0 then
		return 1
	end

	index = tonumber(index) or 1

	if index < 1 then
		return count
	elseif index > count then
		return 1
	end

	return index
end

local function reorderResultsFromIndex(results, index)
	local count = getResultCount(results)
	if count <= 1 or index == 1 then
		return results
	end

	local reordered = {}
	for i = index, count do
		table.insert(reordered, results[i])
	end
	for i = 1, index - 1 do
		table.insert(reordered, results[i])
	end
	return reordered
end

-- Entry point called by the patched ReaderDictionary:showDict, for *every*
-- lookup: the original one triggered by selecting/holding text in the book,
-- and any follow-up triggered by tapping a cross-reference link inside a
-- definition we're already showing (KOReader routes both through the same
-- showDict call; the follow-up case is recognizable because `link` is set
-- and a cascade is already in progress). We only decide here whether this
-- is a new root lookup or a continuation of the current cascade; the actual
-- popup construction lives in renderCascadeFrame() so a breadcrumb tap can
-- reuse it without re-running this decision.
function FloatingDictionary:showPreview(dict_self, word, results, boxes, link, dict_close_callback)
	if #buildPreviewResults(results) <= 0 then
		return true
	end

	-- Cascading is always on: any follow-up lookup stacks on top of the
	-- previous one instead of just replacing it.
	local is_cascade_step = (link ~= nil or self.pending_cascade_step)
		and #self.cascade_history > 0
	self.pending_cascade_step = false

	-- A word picked inside an open definition arrives with no selection
	-- boxes of its own; without them the card falls back to the plain
	-- screen-edge position. Reuse the previous card's boxes so it keeps
	-- exactly the position the user's settings gave it.
	if is_cascade_step and (type(boxes) ~= "table" or #boxes == 0) then
		local previous = self.cascade_history[#self.cascade_history]
		if previous and previous.boxes then
			boxes = previous.boxes
		end
	end

	local frame = {
		word = word,
		results = results,
		boxes = boxes,
		link = link,
		dict_close_callback = dict_close_callback,
	}

	if is_cascade_step then
		-- Continuing an existing cascade: this new card stacks *on top of*
		-- the one currently shown, which stays open underneath it (renderCascadeFrame
		-- pushes rather than replaces). Don't touch popup_stack here.
		table.insert(self.cascade_history, frame)

		-- Depth cap: rather than growing forever, slide the window forward
		-- by dropping the oldest (bottom-most, most hidden) card.
		if #self.cascade_history > CASCADE_MAX_DEPTH then
			table.remove(self.cascade_history, 1)
			local dropped = table.remove(self.popup_stack, 1)
			if dropped then
				pcall(function()
					UIManager:close(dropped)
				end)
			end
		end
	else
		-- Brand new (non-cascaded) lookup: close the whole stack and start
		-- (or restart) the trail fresh. Its own selection boxes decide
		-- top/bottom anchoring for the whole session.
		self:closeAllCards()
		self.cascade_history = { frame }
		self.cascade_anchor_top = shouldAnchorTop(boxes)
	end

	self.cascade_dict_self = dict_self

	return self:renderCascadeFrame()
end

-- Fired by a popup's onHoldReleaseText when the user selects a word inside an
-- already-open definition. Routes through the same ui:handleEvent("LookupWord")
-- path KOReader's own text selection uses, so it reuses stock sdcv/wiki lookup
-- logic; the patched showDict then picks up the result. pending_cascade_step
-- tells showPreview to push this as a new cascade frame instead of treating it
-- as a fresh root lookup that would wipe the stack.
function FloatingDictionary:lookupSelectedWord(dict_self, text)
	if not text or text == "" then
		return true
	end
	dict_self = dict_self or (self.ui and self.ui.dictionary)
	if not dict_self or type(dict_self.onLookupWord) ~= "function" then
		return true
	end

	local highlight = self.ui and self.ui.highlight

	-- onLookupWord's signature has changed across KOReader versions:
	--   older: (word, box, highlight, link)
	--   newer: (word, is_sane, box, highlight, link, dict_close_callback)
	-- debug.getinfo tells us how many declared params this build has (the
	-- colon-defined method includes an implicit leading `self`), so we call
	-- with the matching shape instead of guessing and risking a double fire.
	local nparams
	local info_ok, info = pcall(debug.getinfo, dict_self.onLookupWord, "u")
	if info_ok and info then
		nparams = info.nparams
	end
	logger.warn("FloatingDictionary: lookupSelectedWord text=", text, "nparams=", nparams, "highlight=", highlight)

	self.pending_cascade_step = true
	local ok, err
	if nparams and nparams >= 6 then
		ok, err = pcall(function()
			dict_self:onLookupWord(text, false, nil, highlight, nil)
		end)
	else
		ok, err = pcall(function()
			dict_self:onLookupWord(text, nil, highlight, nil)
		end)
	end
	logger.warn("FloatingDictionary: onLookupWord call ok=", ok, "err=", err)
	if not ok then
		self.pending_cascade_step = false
	end

	return true
end

-- Tapping a non-current breadcrumb word: close every card cascaded after it,
-- then re-render that card. The target may or may not still be alive
-- underneath (it survives unless it was dropped by the CASCADE_MAX_DEPTH
-- limit), so this always explicitly re-renders it instead of assuming it's
-- already showing. Tapping the current (bold, last) word is a no-op.
function FloatingDictionary:onBreadcrumbSelect(index)
	if type(index) ~= "number" or index < 1 or index >= #self.cascade_history then
		return true
	end

	while #self.cascade_history > index do
		self:closeStackTop()
	end

	return self:renderCascadeFrame(true)
end

-- Builds and shows a new card for whatever was just pushed onto (or is now
-- the tail of) self.cascade_history, stacking it on top of any earlier
-- cascade cards -- which stay open underneath, untouched. Pure rendering
-- for that one new card: does not itself touch earlier stack entries.
function FloatingDictionary:renderCascadeFrame(open_forward)
	if open_forward == nil then
		open_forward = false
	end
	local depth = #self.cascade_history
	local top = self.cascade_history[depth]
	if not top then
		return true
	end

	local dict_self = self.cascade_dict_self
	local word, results, boxes, link, dict_close_callback =
		top.word, top.results, top.boxes, top.link, top.dict_close_callback

	local preview_results = buildPreviewResults(
		results,
		false,
		self:getDictionaryRankMap()
	)
	local anchor_top = self.cascade_anchor_top
	local preview_count = #preview_results

	if preview_count <= 0 then
		return true
	end

	-- Only from the 2nd step onward.
	local breadcrumb_labels = nil
	if depth > 1 then
		breadcrumb_labels = {}
		for _, cascade_frame in ipairs(self.cascade_history) do
			table.insert(breadcrumb_labels, cascade_frame.word or "")
		end
	end

	local popup
	local opened_full_popup = false
	local current_index = 1
	local stack_had_this_frame = false

	-- Replaces *this* card in place (same cascade level: paging between
	-- dictionary results, changing font size, etc.) -- not a stack push.
	-- On the very first call for this frame, `popup` is still nil, so this
	-- is a no-op and the card below ends up freshly pushed further down.
	local function closeCurrentPopup()
		if popup then
			pcall(function()
				UIManager:close(popup)
			end)
			local stack = self.popup_stack
			if stack[#stack] == popup then
				table.remove(stack)
			end
			popup = nil
		end
	end

	-- Visually hides every other card currently in popup_stack (older cascade
	-- steps) *without* touching cascade_history: that list is the sole source
	-- of truth for the breadcrumb trail and for what gets rebuilt when the
	-- user taps a breadcrumb word or navigates back, so it's left completely
	-- untouched here. This only closes the on-screen widgets so that, now
	-- that cards can be shorter than the configured max height (dynamic
	-- popup height), a short new card never leaves an older, differently
	-- sized card peeking out from behind it.
	--
	-- Since onBreadcrumbSelect / renderCascadeFrame always rebuild the target
	-- card from cascade_history rather than assuming it's still alive
	-- underneath, hiding these older widgets here is safe: going back via the
	-- breadcrumb re-renders that step fresh instead of depending on it having
	-- stayed open.
	local function hideOlderStackCards()
		local stack = self.popup_stack
		if not stack then
			return
		end
		for i = #stack, 1, -1 do
			local old_popup = stack[i]
			pcall(function()
				UIManager:close(old_popup)
			end)
			table.remove(stack, i)
		end
	end

	local function openFullPopup(index)
		opened_full_popup = true
		-- Escalating to the full native dictionary window ends the whole
		-- cascade: close every stacked card (this one and any older ones
		-- still underneath it). Their dict_close_callbacks are skipped;
		-- this frame's own dict_close_callback is handed off below instead.
		self:closeAllCards(false)
		popup = nil

		local preview_index = normalizeResultIndex(index or current_index, preview_count)
		local source_index = preview_results[preview_index] and preview_results[preview_index].source_index or 1
		local selected_results = reorderResultsFromIndex(results, source_index)
		self.cascade_history = {}
		return self:showOriginalDictionaryPopup(dict_self, word, selected_results, boxes, link, dict_close_callback)
	end

	-- Fired by the card's own tap-outside/swipe/Back dismissal. Pops just
	-- this one card; if there's a cascade card underneath, it's simply left
	-- showing (already alive, nothing to rebuild). Only ends the whole
	-- session (clearing highlight/selection) if this was the last card.
	local function closePreview()
		if not opened_full_popup then
			self:popCard()
		end
		return true
	end

	local function showResult(index)
		current_index = normalizeResultIndex(index, preview_count)
		local preview_entry = preview_results[current_index] or preview_results[1] or {}
		local result = preview_entry.result or {}
		local search_text = self:getSearchText(word, result)
		local preview_payload = self:buildPreviewPayload(word, result, current_index, preview_count)

		-- Kindle style only: the fixed "Dictionary | <buttons>" tab row from the
		-- reference screenshot -- see FloatingDictionaryPopup.kindle_tabs and
		-- :makeKindleTabsRow above.
		--
		-- "Dictionary" is always the first tab. Right after it, on the very same
		-- row, come the buttons the user marked as shown (text buttons and
		-- buttons from other plugins alike), in exactly the order the user
		-- configured. Hidden buttons never appear, and each button appears
		-- once: none of them is repeated in the footer below.
		--
		-- Resolves an external-plugin action (kind "external_button") to a
		-- function that runs it, or nil when the plugin's button isn't
		-- available for this lookup. Shared by the Kindle tab row and the
		-- regular footer so an external button is wired up exactly the same
		-- way in both places.
		local external_specs
		local function getExternalCallback(action)
			external_specs = external_specs
				or self:discoverExternalButtons(dict_self, word, result, current_index, results, boxes, link)
			for _, candidate in ipairs(external_specs) do
				if self:getExternalButtonKey(candidate) == action.ext_key then
					return function()
						return self:runExternalButtonCallback(dict_self, candidate)
					end
				end
			end
			return nil
		end

		local kindle_style = (preview_payload.style_id == POPUP_STYLE_KINDLE)
		-- Under Kindle the button row is ALWAYS the tab row next to
		-- "Dictionary" -- also while the cascade breadcrumb is showing
		-- (the popup draws the breadcrumb above it), so the buttons never
		-- fall back to the bottom section.
		local kindle_tabs_shown = kindle_style
		local kindle_tabs = nil
		if kindle_tabs_shown then
			kindle_tabs = {
				{ label = _("Dictionary"), active = true },
			}
			-- getVisibleActions() already returns every shown button in the
			-- exact order the user configured (text buttons and external
			-- plugin buttons interleaved as they set them). Nothing is
			-- reordered here: Dictionary first, then that order as-is.
			for _, action in ipairs(self:getVisibleActions()) do
				-- The user's own Button Text wins over the default name.
				local tab_label = self:getActionCustomLabel(action.id) or action.label
				if not action.kind then
					local tab_action_id = action.id
					table.insert(kindle_tabs, {
						label = tab_label,
						callback = function()
							return self:runAction(
								tab_action_id, dict_self, search_text, dict_close_callback)
						end,
					})
				elseif action.kind == "external_button" then
					local ext_callback = getExternalCallback(action)
					if ext_callback then
						table.insert(kindle_tabs, {
							label = tab_label,
							callback = function()
								-- Same as a footer button tap: close this card,
								-- then run the plugin's own callback.
								if popup then
									UIManager:close(popup)
								end
								return ext_callback()
							end,
						})
					end
					-- Nav arrows (prev/next) are the only kind that stays
					-- on the footer.
				end
			end
		end

		local action_specs = {}
		for _, action in ipairs(self:getVisibleActions()) do
			-- Kindle: text buttons AND external-plugin buttons already show
			-- on the tab row next to "Dictionary"; they are never duplicated
			-- down here. Only the prev/next arrows stay on the footer.
			if kindle_tabs_shown and (not action.kind or action.kind == "external_button") then
				-- skip
			elseif action.kind == "nav_prev" then
				local spec = self:getActionIconSpec(action.id)
				spec.disabled = preview_count <= 1
				table.insert(action_specs, {
					spec = spec,
					callback = function()
						if preview_count > 1 then
							return showResult(current_index - 1)
						end
					end,
				})
			elseif action.kind == "nav_next" then
				local spec = self:getActionIconSpec(action.id)
				spec.disabled = preview_count <= 1
				table.insert(action_specs, {
					spec = spec,
					callback = function()
						if preview_count > 1 then
							return showResult(current_index + 1)
						end
					end,
				})
			elseif action.kind == "external_button" then
				local ext_callback = getExternalCallback(action)
				if ext_callback then
					table.insert(action_specs, {
						spec = self:getActionIconSpec(action.id),
						callback = ext_callback,
					})
				end
			else
				table.insert(action_specs, {
					spec = self:getActionIconSpec(action.id),
					-- Told to onActionButton below so it can hold off closing
					-- this card until NetworkMgr:runWhenOnline confirms the
					-- lookup can actually happen (see runAction).
					needs_network = (action.id == ACTION_WIKIPEDIA or action.id == ACTION_TRANSLATE) or nil,
					callback = function()
						-- Only "Save for review" actually uses this; computed
						-- lazily here (not for every action) since it's the
						-- current dictionary result's own definition, already
						-- HTML-stripped, used to seed Vocabulary Builder's
						-- entry when that plugin is installed.
						local definition_text = action.id == ACTION_VOCABULARY
							and htmlToPlainText(result.definition, 500) or nil
						return self:runAction(action.id, dict_self, search_text, dict_close_callback, definition_text)
					end,
				})
			end
		end

		closeCurrentPopup()

		popup = FloatingDictionaryPopup:new({
			html_body = preview_payload.html_body,
			css = preview_payload.css,
			html_resource_directory = preview_payload.html_resource_directory,
			button_face = preview_payload.button_face,
			button_icon_size = preview_payload.button_icon_size,
			button_row_height = preview_payload.button_row_height,
			style_id = preview_payload.style_id,
			card_height_ratio = self:getCardHeightRatio(),
			border_thickness = self:getPopupBorderThickness(),
			border_color = self:getPopupBorderColor(),
			doc_font_size = self:getInterfaceFontSize(),
			dialog = dict_self and dict_self.dialog,
			result_count = preview_count,
			anchor_top = anchor_top,
			boxes = boxes,
			popup_position_mode = self:getPopupPositionMode(),
			breadcrumb_labels = breadcrumb_labels,
			breadcrumb_callback = function(index)
				return self:onBreadcrumbSelect(index)
			end,
			kindle_tabs = kindle_tabs,
			lookup_word_callback = function(text)
				return self:lookupSelectedWord(dict_self, text)
			end,
			actions = action_specs,
			open_callback = function()
				return openFullPopup(current_index)
			end,
			prev_callback = function()
				return showResult(current_index - 1)
			end,
			next_callback = function()
				return showResult(current_index + 1)
			end,
			open_button_settings_callback = function()
				return self:showButtonSettingsMenu(function()
					return showResult(current_index)
				end)
			end,
			close_preview_callback = closePreview,
		})

		local is_new_card = not stack_had_this_frame
		stack_had_this_frame = true

		if is_new_card then
			-- This is a brand new cascade step (a fresh lookup pushed on top,
			-- or the target card after a breadcrumb tap): hide every other
			-- card still sitting in popup_stack first, so this new card is
			-- always the only one visible on screen. Their data stays intact
			-- in cascade_history, so the breadcrumb trail and "go back" both
			-- keep working exactly as before -- only the stale on-screen
			-- widgets (which, with dynamic popup height, could otherwise peek
			-- out from behind a shorter new card) are removed.
			hideOlderStackCards()
		end

		table.insert(self.popup_stack, popup)
		self.current_popup = popup
		if is_new_card then
			-- Brand new card for this cascade frame: left-to-right when it's
			-- a fresh cascade step (root lookup or selecting a word), or
			-- right-to-left when it's re-rendered after going back via the
			-- breadcrumb.
			FloatingDictAnim.animateShow(popup, open_forward)
		else
			-- Same cascade level being redrawn in place (paging results,
			-- font size change, etc.): no transition, just show.
			UIManager:show(popup)
		end

		-- UIManager:show always inserts a new (non-modal) widget on top of
		-- every other non-modal widget already in the window stack -- so
		-- the dictionary card just (re)shown above would otherwise end up
		-- ABOVE the small action menu (FloatingActionMenu) whenever the
		-- card is rebuilt after the menu was already showing (e.g. paging
		-- to another dictionary's result via swipe). That silently buried
		-- the action menu underneath the new card: its buttons stopped
		-- receiving taps at all, and a tap landing where they used to be
		-- instead hit the dictionary card's own "tap outside my card"
		-- handling, closing the whole session (both boxes at once) instead
		-- of running the button's action. Re-showing the action menu right
		-- after moves it back to the top of the stack, restoring the
		-- intended order (dictionary card, action menu on top of it) with
		-- no visual change since it doesn't move or repaint differently.
		self:keepActionMenuOnTop()

		return true
	end

	return showResult(1)
end

-- Backwards-compatible alias for older local edits/references.
FloatingDictionary.showFootnotePreview = FloatingDictionary.showPreview

-- =============================================================================
-- Word review ("Palabra recordada")
-- =============================================================================
--
-- Shows one word from the current book's own lookup history (see
-- wordreview.lua) using the exact same floating popup as a normal lookup --
-- same dictionaries, same order, same max-height/scroll behavior -- but:
--   * no breadcrumb/cascade navigation (this isn't part of any lookup trail)
--   * a left-aligned title identifying it as a review
--   * this lookup itself is never recorded into the history (it would
--     otherwise inflate the reviewed word's own count every time it's shown)
--
-- Entirely independent of cascade_history/popup_stack/cascade_dict_self:
-- a review card is deliberately its own, self-contained little session, so
-- it can never interfere with (or be interfered with by) an in-progress
-- cascade of real lookups, and closing it never needs to touch that state.
function FloatingDictionary:showReviewPopup(word, results)
	local preview_results = buildPreviewResults(
		results,
		false,
		self:getDictionaryRankMap()
	)
	local preview_count = #preview_results
	if preview_count <= 0 then
		return true
	end

	-- Every review card ever shown (e.g. one left over from opening the
	-- book, plus a new one from waking up right after) is tracked in this
	-- single shared stack on self, exactly like the normal lookup's
	-- popup_stack -- so a brand new review popup can hide the previous one
	-- instead of stacking visibly on top of it, and a tap-outside on
	-- whichever one is topmost can tear down the *entire* stack in one go,
	-- leaving nothing behind. Created lazily so existing instances (from
	-- before this stack existed) still work.
	self.review_popup_stack = self.review_popup_stack or {}

	local review_popup
	local current_index = 1

	-- A brand new review card (e.g. one triggered by waking from sleep)
	-- must not stack visibly on top of a previous, still-open one (e.g.
	-- from opening the book) -- it should simply replace it, the same way
	-- a fresh non-cascaded lookup replaces the whole normal popup_stack.
	-- Closing them here, upfront, means only ever one review widget is
	-- actually on screen at a time.
	local function closePreviousReviewCards()
		while #self.review_popup_stack > 0 do
			local old_popup = table.remove(self.review_popup_stack)
			pcall(function()
				UIManager:close(old_popup)
			end)
		end
	end
	closePreviousReviewCards()

	-- Closes and removes just this card's own widget from the shared stack,
	-- without touching any other review card that might also be in it.
	local function closeReviewPopup()
		if review_popup then
			pcall(function()
				UIManager:close(review_popup)
			end)
			for i, p in ipairs(self.review_popup_stack) do
				if p == review_popup then
					table.remove(self.review_popup_stack, i)
					break
				end
			end
			review_popup = nil
		end
	end

	-- Closes and removes every review card currently in the shared stack,
	-- bottom to top -- used on tap-outside so the whole trail of review
	-- popups disappears at once, exactly like the normal dictionary
	-- popup's tap-outside closes its entire popup_stack. Also exposed on
	-- self so onSuspend/destroy (which have no other reference to any of
	-- these cards, since they're deliberately kept outside
	-- popup_stack/cascade_history) can still find and close them all when
	-- the device goes to sleep or the plugin is torn down.
	local function closeAllReviewPopups()
		while #self.review_popup_stack > 0 do
			local popup = table.remove(self.review_popup_stack)
			pcall(function()
				UIManager:close(popup)
			end)
		end
		review_popup = nil
	end
	self.close_review_popup = closeAllReviewPopups

	local function showReviewResult(index)
		current_index = normalizeResultIndex(index, preview_count)
		local preview_entry = preview_results[current_index] or preview_results[1] or {}
		local result = preview_entry.result or {}
		local preview_payload = self:buildPreviewPayload(word, result, current_index, preview_count)

		-- Only paging and font-size actions are offered here: every other
		-- action (highlight, add to vocabulary, translate, search-in-book,
		-- external dictionary buttons) is built around a real text
		-- selection/dict_self context from an actual lookup, which a review
		-- card -- deliberately triggered on book open, with no selection
		-- involved -- never has. Rather than risk a broken or misleading
		-- action, the review card's footer simply doesn't offer them.
		local action_specs = {}
		for _, action in ipairs(self:getVisibleActions()) do
			if action.kind == "nav_prev" then
				local spec = self:getActionIconSpec(action.id)
				spec.disabled = preview_count <= 1
				table.insert(action_specs, {
					spec = spec,
					callback = function()
						if preview_count > 1 then
							return showReviewResult(current_index - 1)
						end
					end,
				})
			elseif action.kind == "nav_next" then
				local spec = self:getActionIconSpec(action.id)
				spec.disabled = preview_count <= 1
				table.insert(action_specs, {
					spec = spec,
					callback = function()
						if preview_count > 1 then
							return showReviewResult(current_index + 1)
						end
					end,
				})
			end
		end

		closeReviewPopup()

		review_popup = FloatingDictionaryPopup:new({
			html_body = preview_payload.html_body,
			css = preview_payload.css,
			html_resource_directory = preview_payload.html_resource_directory,
			button_face = preview_payload.button_face,
			button_icon_size = preview_payload.button_icon_size,
			button_row_height = preview_payload.button_row_height,
			style_id = preview_payload.style_id,
			card_height_ratio = self:getCardHeightRatio(),
			border_thickness = self:getPopupBorderThickness(),
			border_color = self:getPopupBorderColor(),
			doc_font_size = self:getInterfaceFontSize(),
			dialog = nil,
			result_count = preview_count,
			anchor_top = false,
			center_on_screen = true,
			custom_title = _("Word to review"),
			actions = action_specs,
			open_callback = nil,
			prev_callback = function()
				return showReviewResult(current_index - 1)
			end,
			next_callback = function()
				return showReviewResult(current_index + 1)
			end,
			open_button_settings_callback = function()
				return self:showButtonSettingsMenu(function()
					return showReviewResult(current_index)
				end)
			end,
			close_preview_callback = function()
				-- Tap-outside must behave exactly like the normal dictionary
				-- popup: it closes the *entire* stack of currently open
				-- review cards (self.review_popup_stack), leaving nothing
				-- visible, rather than only the topmost one. Going through
				-- self.close_review_popup here -- instead of closing just
				-- this card's own widget -- guarantees every review popup
				-- the plugin currently knows about is torn down together, so
				-- none can survive a tap-outside and stay stuck on screen
				-- swallowing taps for the rest of the session.
				if self.close_review_popup then
					pcall(self.close_review_popup)
				else
					closeReviewPopup()
				end
				return true
			end,
		})

		-- Track this card in the shared stack so a later review popup (e.g.
		-- from the next resume) can close it before showing itself, and so
		-- a tap-outside on any review card closes this one too.
		table.insert(self.review_popup_stack, review_popup)

		-- The real, normal-lookup popup always gets a live dialog widget
		-- here (dialog = dict_self.dialog), because ScrollHtmlWidget/
		-- HtmlBoxWidget uses that reference internally whenever a swipe
		-- (change dictionary) or a scroll/pan (long definitions) triggers
		-- one of its own redraw/dirty calls. The review popup has no
		-- dict_self at all (it isn't triggered by a real lookup), so it was
		-- built with dialog = nil; ScrollHtmlWidget reaching into that nil
		-- reference during exactly those two gestures -- swipe between
		-- dictionaries, or pan/scroll a long definition -- is what crashed
		-- the whole reader. See FloatingDictionaryPopup:init() below, which
		-- now falls back to using the popup itself as the dialog whenever
		-- none was supplied, so the html widget is built with a valid,
		-- always-live reference from the start instead of nil.

		UIManager:show(review_popup)
		return true
	end

	return showReviewResult(1)
end

-- =============================================================================
-- FastDict: instant (in-process) dictionary lookups.
--
-- Hooks ReaderDictionary.rawSdcv -- a layer *below* the showDict patch this
-- plugin already installs above -- and answers exact-search lookups with
-- the in-process StarDict engine (engine.lua/stardict.lua/dictzip.lua).
-- Fuzzy searches, special query syntax, unsupported dictionaries, and any
-- engine error fall through to the original sdcv code path unchanged, so
-- this can only ever speed lookups up: the showDict patch above still sees
-- exactly the same shape of results it always did, from whichever path
-- produced them, and renders the floating popup exactly as before.
--
-- Kept as its own clearly-delimited section so it can be read/maintained
-- independently of the popup/rendering code above: nothing in this section
-- touches popup_stack, cascade state, or any display-mode logic, and
-- nothing above this line depends on FastDict being present.
-- =============================================================================

-- Shared across FloatingDictionary instances (a new instance is created per
-- document, but the rawSdcv hook -- like the showDict one above -- must
-- only ever be installed once per app run).
local fastdict_shared = {
	engine = nil,
	orig_rawSdcv = nil,
	session_disabled = false,
}

function FloatingDictionary:isFastDictEnabled()
	return G_reader_settings:nilOrTrue(SETTING_FASTDICT_ENABLED)
end

function FloatingDictionary:setFastDictEnabled(enabled)
	G_reader_settings:saveSetting(SETTING_FASTDICT_ENABLED, enabled and true or false)
	fastdict_shared.session_disabled = false
end

-- Builds (memoized) the engine for a given ReaderDictionary instance: dict
-- dirs are its data_dir plus a sibling "_ext" dir when present, matching
-- how KOReader itself locates user-installed dictionaries alongside the
-- built-in ones.
function FloatingDictionary:getFastDictEngine(rd)
	if not fastdict_shared.engine then
		local dict_dirs = { rd.data_dir }
		local dict_ext = rd.data_dir .. "_ext"
		if lfs.attributes(dict_ext, "mode") == "directory" then
			table.insert(dict_dirs, dict_ext)
		end
		local cache_dir = DataStorage:getDataDir() .. "/cache"
		util.makePath(cache_dir)
		fastdict_shared.engine = engine_mod.new({
			dict_dirs = dict_dirs,
			cache_dir = cache_dir,
		})
	end
	return fastdict_shared.engine
end

-- Installs the rawSdcv hook exactly once per app run (idempotent, like
-- patchDictionary above), regardless of how many FloatingDictionary
-- instances get init()ed across documents.
function FloatingDictionary:patchFastDict()
	if fastdict_shared.orig_rawSdcv then
		return
	end

	local ReaderDictionary = self.ui and self.ui.dictionary and self.ui.dictionary.class
	if not ReaderDictionary then
		-- Fall back to requiring the module directly: works whether or not
		-- self.ui.dictionary exposes its own class table.
		local ok, mod = pcall(require, "apps/reader/modules/readerdictionary")
		if not ok or not mod then
			logger.warn("FastDict: ReaderDictionary module not available, instant lookups disabled.")
			return
		end
		ReaderDictionary = mod
	end

	fastdict_shared.orig_rawSdcv = ReaderDictionary.rawSdcv
	local plugin = self

	ReaderDictionary.rawSdcv = function(rd, words, dict_names, fuzzy_search, lookup_progress_msg)
		if plugin:isFastDictEnabled() and not fastdict_shared.session_disabled and not fuzzy_search then
			local t0 = os.clock()
			local ok, results_or_err, reason = pcall(function()
				return plugin:getFastDictEngine(rd):lookup_words(words, dict_names)
			end)
			if ok then
				if results_or_err then
					logger.dbg(string.format(
						"FastDict: answered lookup in %.1f ms", (os.clock() - t0) * 1000))
					return false, results_or_err
				end
				logger.dbg("FastDict: deferring to sdcv:", reason)
			else
				logger.warn("FastDict: engine error, disabled for this session:", results_or_err)
				fastdict_shared.session_disabled = true
			end
		end
		return fastdict_shared.orig_rawSdcv(rd, words, dict_names, fuzzy_search, lookup_progress_msg)
	end
end

-- Builds (or rebuilds) the sidecar offset caches for every installed
-- dictionary. Runs on UIManager:nextTick so the "building…" InfoMessage
-- actually gets painted before the (potentially slow, first-run-only) scan
-- blocks the UI thread.
function FloatingDictionary:buildFastDictCaches(rebuild)
	local rd = self.ui and self.ui.dictionary
	if not rd then
		return
	end
	local info = InfoMessage:new({ text = _("FastDict: building dictionary index caches…") })
	UIManager:show(info)
	UIManager:forceRePaint()
	UIManager:nextTick(function()
		local engine = self:getFastDictEngine(rd)
		local t0 = os.clock()
		local ok, err
		if rebuild then
			ok, err = engine:rebuild_all()
		else
			ok, err = engine:build_all()
		end
		UIManager:close(info)
		if ok then
			UIManager:show(InfoMessage:new({
				text = T(_("FastDict: caches ready (%1 s)."),
					string.format("%.1f", os.clock() - t0)),
			}))
		else
			UIManager:show(InfoMessage:new({
				text = T(_("FastDict: cache build failed: %1"), tostring(err)),
			}))
		end
	end)
end

-- Radio-free (independent) submenu for FastDict, nested under "Floating
-- Dictionary" in the KOReader menu: FastDict is a lookup-speed optimization
-- layered underneath the popup/display-mode features above it, not another
-- exclusive display mode, so it gets its own toggle rather than joining the
-- Display mode radio group.
function FloatingDictionary:genFastDictMenu()
	return {
		{
			text = _("Enable instant lookups"),
			checked_func = function()
				return self:isFastDictEnabled()
			end,
			callback = function()
				self:setFastDictEnabled(not self:isFastDictEnabled())
			end,
		},
		{
			text = _("Build index caches now"),
			callback = function()
				self:buildFastDictCaches(false)
			end,
		},
		{
			text = _("Rebuild index caches"),
			callback = function()
				self:buildFastDictCaches(true)
			end,
			separator = true,
		},
		{
			text_func = function()
				if fastdict_shared.session_disabled then
					return _("Status: error — using sdcv (see log)")
				end
				if not fastdict_shared.engine then
					return _("Status: idle (loads on first lookup)")
				end
				local n_ok, n_bad = 0, 0
				for _, s in ipairs(fastdict_shared.engine:status()) do
					if s.supported then
						n_ok = n_ok + 1
					else
						n_bad = n_bad + 1
					end
				end
				return T(_("Status: %1 dictionaries via FastDict, %2 via sdcv"), n_ok, n_bad)
			end,
			keep_menu_open = true,
			callback = function() end,
		},
	}
end

return FloatingDictionary