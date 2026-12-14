; =============================================================================
;- DRAG BADGE — floating cursor chip for cross-window drag sessions
; =============================================================================
; A single reusable borderless, topmost, click-through window that follows the
; OS cursor during a DnD session (see DndService.pb). It is the ONLY drag
; image of a torn tab — shown over the source window, other windows and the
; desktop alike — so the drag looks the same everywhere (no hand-over between
; an in-page chip and a native one).
;
; Look: the badge looks like the dragged item does in the page. The source
; measures its own DOM and sends, in the badge spec, the item's box (height,
; width, horizontal padding, corner radius), its colours (the surface under
; it, the selected tint, text/icon colour, hint colour, border) and its label
; font and icon size — CSS px and "#rrggbbaa" colours. SetAppearance() takes
; them, in the host's logical units (CSS px = points on macOS, DIPs on a
; DPI-aware Windows host); whatever is missing keeps a default (a dark chip).
; Drawn: a rounded box in the background colour with a 1px border (Vynce
; sends its tab's pill: the pill's box, its colour as seen over the bar, a
; transparent border), an optional inset tint (selectedBackground: 2px in
; from the sides, 4px from top and bottom), lucide's `square-terminal` glyph
; (from its own 24×24 geometry, stroke 2), the label, and the hint. A known
; width is kept exactly: the label is truncated to leave the hint room.
;
; Styles — what the badge promises will happen on release (only the hint):
;   #Style_NewWindow — anywhere but a drop zone (the desktop, a foreign app,
;                      the source window, another window outside its zone):
;                      release opens a new window there; hint "New Window"
;   #Style_Move      — over an accepting drop zone: release moves the tab
;                      there; no hint
;
; Rendering, per platform — each one sharp at every display scale:
;   macOS   — no bitmap at all: a transparent NSWindow holding a layer-backed
;             view (CALayer corner radius + border, so the rounded corners are
;             antialiased against whatever is underneath; the pill a CALayer
;             too), NSTextFields in the system font (the page's `system-ui`)
;             and the glyph as a CAShapeLayer path. AppKit renders the view
;             and its text at the backing scale of the screen the badge is on;
;             the shape layer's contentsScale follows that scale (checked on
;             every move).
;   Windows — a per-pixel-alpha layered window (UpdateLayeredWindow): the chip
;             is drawn with VectorDrawing into a 32-bit image at the physical
;             pixel size (logical size × DesktopResolutionX()), premultiplied,
;             and handed to the compositor — antialiased rounded corners.
;   Linux   — a canvas, drawn at the canvas's real pixel size. Without a
;             compositor there is no window transparency to rely on, so the
;             chip is a plain rectangle (no corner pixels to show the wrong
;             colour).
;
; macOS specifics (the only fully supported platform today — DndService gates
; the whole feature to macOS): popup window level, ignoresMouseEvents (also
; excludes the badge from WindowFromPoint-style hit tests), joins all Spaces.
;
; No Cocoa work may happen in WebKit callbacks (docs/app-close.md) — all
; procedures here are called from the DndService timer tick / Init, which run
; on the main event loop.

DeclareModule DragBadge
  Enumeration ; badge visual style
    #Style_NewWindow
    #Style_Move
  EndEnumeration

  ; The dragged item's look (see the header). Sizes in logical units, colours
  ; "#rrggbb" or "#rrggbbaa"; 0 / "" = the default for that one.
  Structure Appearance
    fontSize.d
    fontWeight.i         ; CSS weight, 100–900
    iconSize.d
    height.d
    width.d              ; the item's own width; the badge grows past it only for the hint
    paddingX.d
    radius.d
    background.s
    selectedBackground.s ; "" = not selected (no pill)
    color.s              ; label and icon
    hintColor.s
    borderColor.s
  EndStructure

  Declare Init()
  Declare.i GetWindow()          ; PB window number, 0 when Init failed/not run
  Declare.i CocoaWindowNumber()  ; NSWindow windowNumber (macOS), else 0
  ; Takes effect at the next Show().
  Declare SetAppearance(*a.Appearance)
  Declare Show(icon.s, label.s, style.i, x.i, y.i)  ; x/y: cursor in PB desktop coords
  Declare Move(x.i, y.i)
  Declare Hide()
  Declare.i IsVisible()
EndDeclareModule

Module DragBadge
  Global BadgeWindow.i = 0
  Global Visible.i = #False
  Global CurIcon.s, CurLabel.s
  Global CurStyle.i = -1
  Global CurW.i = 0, CurH.i = 0

  ; The resolved look, every field filled (defaults applied).
  Structure Look
    fontSize.d : fontWeight.i : glyph.d
    height.i : width.i : padX.d : radius.d
    bg.l : pill.l : hasPill.i : fg.l : hintCol.l : border.l
  EndStructure
  Global L.Look
  Global LookKey.s = "-"       ; the last SetAppearance input, to skip no-op redraws
  Global LookDirty.i = #True

  ; Offset from the cursor hotspot so the chip never sits under the pointer tip.
  #OffsetX = 16
  #OffsetY = 20
  #DefMaxLabelWidth = 150
  #GlyphGap = 8          ; the page tab's icon gap (`mr-2`)
  #HintGap = 8
  #MinWidth = 44
  #PillInsetX = 2        ; the page tab's pill: 2px in from the sides…
  #PillInsetY = 4        ; …and 4px from the top and bottom

  ; "#rrggbb" / "#rrggbbaa" → RGBA; `fallback` when empty or malformed.
  Procedure.l ParseHexColor(hex.s, fallback.l)
    hex = Trim(hex)
    If Left(hex, 1) <> "#" : ProcedureReturn fallback : EndIf
    hex = Mid(hex, 2)
    If Len(hex) <> 6 And Len(hex) <> 8 : ProcedureReturn fallback : EndIf
    Protected i.i, c.s = UCase(hex)
    For i = 1 To Len(c)
      If Not FindString("0123456789ABCDEF", Mid(c, i, 1)) : ProcedureReturn fallback : EndIf
    Next
    Protected r.i = Val("$" + Mid(c, 1, 2)), g.i = Val("$" + Mid(c, 3, 2)), b.i = Val("$" + Mid(c, 5, 2))
    Protected a.i = 255
    If Len(c) = 8 : a = Val("$" + Mid(c, 7, 2)) : EndIf
    ProcedureReturn RGBA(r, g, b, a)
  EndProcedure

  Procedure.d Clamp(v.d, lo.d, hi.d)
    If v < lo : ProcedureReturn lo : EndIf
    If v > hi : ProcedureReturn hi : EndIf
    ProcedureReturn v
  EndProcedure

  Procedure ResolveLook(*a.Appearance)
    ; Defaults: the dark chip the badge had before it was told any look.
    L\fontSize = 12 : L\fontWeight = 500 : L\glyph = 16
    L\height = 30 : L\width = 0 : L\padX = 9 : L\radius = 7
    L\bg = RGBA(24, 26, 32, 242) : L\fg = RGBA(229, 231, 235, 255)
    L\hintCol = RGBA(107, 114, 128, 255) : L\border = RGBA(59, 130, 246, 255)
    L\pill = 0 : L\hasPill = #False
    If *a
      If *a\fontSize > 0 : L\fontSize = Clamp(*a\fontSize, 8, 32) : EndIf
      If *a\fontWeight > 0 : L\fontWeight = Clamp(*a\fontWeight, 100, 900) : EndIf
      If *a\iconSize > 0 : L\glyph = Clamp(*a\iconSize, 8, 48) : EndIf
      If *a\height > 0 : L\height = Round(Clamp(*a\height, 20, 80), #PB_Round_Nearest) : EndIf
      If *a\width > 0 : L\width = Round(Clamp(*a\width, 40, 600), #PB_Round_Nearest) : EndIf
      If *a\paddingX >= 0 And *a\paddingX <= 40 And (*a\paddingX > 0 Or *a\width > 0)
        L\padX = *a\paddingX
      EndIf
      If *a\radius > 0 : L\radius = Clamp(*a\radius, 0, 20) : EndIf
      L\bg = ParseHexColor(*a\background, L\bg)
      L\fg = ParseHexColor(*a\color, L\fg)
      L\hintCol = ParseHexColor(*a\hintColor, L\hintCol)
      L\border = ParseHexColor(*a\borderColor, L\border)
      If *a\selectedBackground <> ""
        L\pill = ParseHexColor(*a\selectedBackground, 0)
        L\hasPill = Bool(Alpha(L\pill) > 0)
      EndIf
    EndIf
    ; The chip must hold the glyph and the text.
    Protected minH.i = Round(L\glyph, #PB_Round_Up) + 8
    If Round(L\fontSize * 2, #PB_Round_Up) > minH : minH = Round(L\fontSize * 2, #PB_Round_Up) : EndIf
    If L\height < minH : L\height = minH : EndIf
  EndProcedure

  Procedure SetAppearance(*a.Appearance)
    Protected key.s = ""
    If *a
      key = StrD(*a\fontSize) + "|" + Str(*a\fontWeight) + "|" + StrD(*a\iconSize) + "|" +
            StrD(*a\height) + "|" + StrD(*a\width) + "|" + StrD(*a\paddingX) + "|" + StrD(*a\radius) + "|" +
            *a\background + "|" + *a\selectedBackground + "|" + *a\color + "|" + *a\hintColor + "|" + *a\borderColor
    EndIf
    If key <> LookKey
      LookKey = key
      ResolveLook(*a)
      LookDirty = #True
    EndIf
  EndProcedure

  ; The hint ("New Window") is one px smaller than the label, as the page's
  ; torn chip drew it (11px beside a 12px label).
  Procedure.d HintFontSize()
    ProcedureReturn L\fontSize - 1
  EndProcedure

  Procedure.s HintOf(style.i)
    If style = #Style_Move : ProcedureReturn "" : EndIf
    ProcedureReturn "New Window"
  EndProcedure

  ; Room for the label: the item's own label area when its width is known
  ; (less the hint's, which shares it), else a fixed cap.
  Procedure.i LabelMax(hintW.d)
    If L\width > 0
      Protected room.i = L\width - 2 * L\padX - Round(L\glyph, #PB_Round_Up) - #GlyphGap
      If hintW > 0 : room - #HintGap - Round(hintW, #PB_Round_Up) : EndIf
      If room < 24 : room = 24 : EndIf
      ProcedureReturn room
    EndIf
    ProcedureReturn #DefMaxLabelWidth
  EndProcedure

  ; Badge width: exactly the item's own width when it is known (the label
  ; gives way to the hint), else what the content needs.
  Procedure.i BadgeWidth(labelW.d, hintW.d)
    If L\width > 0 : ProcedureReturn L\width : EndIf
    Protected w.i = Round(2 * L\padX, #PB_Round_Up) + Round(L\glyph, #PB_Round_Up) + #GlyphGap
    If labelW > 0 : w + Round(labelW, #PB_Round_Up) : EndIf
    If hintW > 0 : w + #HintGap + Round(hintW, #PB_Round_Up) : EndIf
    If w < L\width : w = L\width : EndIf
    If w < #MinWidth : w = #MinWidth : EndIf
    ProcedureReturn w
  EndProcedure

  CompilerIf #PB_Compiler_OS = #PB_OS_MacOS
    ; ---------------------------------------------------------------- macOS --
    Global ChipView.i = 0, PillLayer.i = 0, GlyphLayer.i = 0, LabelField.i = 0, HintField.i = 0
    Global CurScale.d = 0

    #NSLineBreakByTruncatingTail = 4

    ImportC "-framework CoreGraphics"
      CGPathCreateMutable()
      CGPathMoveToPoint(path, *m, x.d, y.d)
      CGPathAddLineToPoint(path, *m, x.d, y.d)
      CGPathAddArcToPoint(path, *m, x1.d, y1.d, x2.d, y2.d, r.d)
      CGPathCloseSubpath(path)
      CGPathRelease(path)
    EndImport

    Procedure.i NSColorOf(rgba.l)
      Protected r.d = Red(rgba) / 255.0, g.d = Green(rgba) / 255.0
      Protected b.d = Blue(rgba) / 255.0, a.d = Alpha(rgba) / 255.0
      ProcedureReturn CocoaMessage(0, 0, "NSColor colorWithSRGBRed:@", @r,
                                         "green:@", @g, "blue:@", @b, "alpha:@", @a)
    EndProcedure

    Procedure.i CGColorOf(rgba.l)
      ProcedureReturn CocoaMessage(0, NSColorOf(rgba), "CGColor")
    EndProcedure

    ; CSS font-weight → NSFontWeight (AppKit's -1…1 scale).
    Procedure.d NSWeightOf(cssWeight.i)
      Select cssWeight
        Case 0 To 149   : ProcedureReturn -0.8   ; ultra light
        Case 150 To 249 : ProcedureReturn -0.6   ; thin
        Case 250 To 349 : ProcedureReturn -0.4   ; light
        Case 350 To 449 : ProcedureReturn 0.0    ; regular
        Case 450 To 549 : ProcedureReturn 0.23   ; medium
        Case 550 To 649 : ProcedureReturn 0.3    ; semibold
        Case 650 To 749 : ProcedureReturn 0.4    ; bold
        Case 750 To 849 : ProcedureReturn 0.56   ; heavy
        Default         : ProcedureReturn 0.62   ; black
      EndSelect
    EndProcedure

    Procedure SetSystemFont(field.i, size.d, cssWeight.i)
      Protected weight.d = NSWeightOf(cssWeight)
      Protected font.i = CocoaMessage(0, 0, "NSFont systemFontOfSize:@", @size, "weight:@", @weight)
      If font : CocoaMessage(0, field, "setFont:", font) : EndIf
    EndProcedure

    Procedure.i MakeLabel()
      Protected empty.s = ""
      Protected field.i = CocoaMessage(0, 0, "NSTextField labelWithString:$", @empty)
      If field
        CocoaMessage(0, field, "setLineBreakMode:", #NSLineBreakByTruncatingTail)
        CocoaMessage(0, field, "setMaximumNumberOfLines:", 1)
        CocoaMessage(0, ChipView, "addSubview:", field)
      EndIf
      ProcedureReturn field
    EndProcedure

    Procedure SetFrame(view.i, x.d, y.d, w.d, h.d)
      Protected r.NSRect
      r\origin\x = x : r\origin\y = y : r\size\width = w : r\size\height = h
      CocoaMessage(0, view, "setFrame:@", @r)
    EndProcedure

    ; Width a label needs for its text, in points (rounded up so the text is
    ; never truncated by a fraction of a point).
    Procedure.i FittingWidth(field.i, text.s)
      Protected sz.NSSize
      CocoaMessage(0, field, "setStringValue:$", @text)
      CocoaMessage(@sz, field, "fittingSize")
      ProcedureReturn Round(sz\width, #PB_Round_Up)
    EndProcedure

    Procedure.i FittingHeight(field.i)
      Protected sz.NSSize
      CocoaMessage(@sz, field, "fittingSize")
      ProcedureReturn Round(sz\height, #PB_Round_Up)
    EndProcedure

    ; The shape layer is not a view's layer, so AppKit does not set its
    ; contentsScale: keep it at the window's backing scale, or the glyph is
    ; rasterised at 1x and blurry on a Retina screen.
    Procedure SyncScale()
      If Not GlyphLayer Or Not BadgeWindow : ProcedureReturn : EndIf
      Protected sc.d
      CocoaMessage(@sc, WindowID(BadgeWindow), "backingScaleFactor")
      If sc > 0 And sc <> CurScale
        CurScale = sc
        CocoaMessage(0, GlyphLayer, "setContentsScale:@", @sc)
      EndIf
    EndProcedure

    ; lucide `square-terminal` (24×24): rect 3,3 18×18 r2; chevron 7,11 → 9,9
    ; → 7,7; underscore 11,13 → 15,13. Flipped into the layer's y-up space.
    Procedure UpdateGlyphPath()
      Protected k.d = L\glyph / 24.0, s.d = L\glyph
      Protected path = CGPathCreateMutable()
      If Not path : ProcedureReturn : EndIf
      Protected x0.d = 3 * k, y0.d = 3 * k, x1.d = 21 * k, y1.d = 21 * k, r.d = 2 * k
      ; Rounded rect (symmetric, so the y-flip is a no-op for it).
      CGPathMoveToPoint(path, 0, x0 + r, y0)
      CGPathAddArcToPoint(path, 0, x1, y0, x1, y1, r)
      CGPathAddArcToPoint(path, 0, x1, y1, x0, y1, r)
      CGPathAddArcToPoint(path, 0, x0, y1, x0, y0, r)
      CGPathAddArcToPoint(path, 0, x0, y0, x1, y0, r)
      CGPathCloseSubpath(path)
      CGPathMoveToPoint(path, 0, 7 * k, s - 11 * k)
      CGPathAddLineToPoint(path, 0, 9 * k, s - 9 * k)
      CGPathAddLineToPoint(path, 0, 7 * k, s - 7 * k)
      CGPathMoveToPoint(path, 0, 11 * k, s - 13 * k)
      CGPathAddLineToPoint(path, 0, 15 * k, s - 13 * k)
      CocoaMessage(0, GlyphLayer, "setPath:", path)
      CGPathRelease(path)
      Protected lw.d = 2 * k
      CocoaMessage(0, GlyphLayer, "setLineWidth:@", @lw)
    EndProcedure

    Procedure InitPlatform()
      Protected nsWin = WindowID(BadgeWindow)
      ; NSPopUpMenuWindowLevel — above every normal app window.
      CocoaMessage(0, nsWin, "setLevel:", 101)
      ; Click-through: mouse events pass to whatever is underneath, and
      ; windowNumberAtPoint-based hit tests can exclude it explicitly.
      CocoaMessage(0, nsWin, "setIgnoresMouseEvents:", #YES)
      ; CanJoinAllSpaces (1<<0) | FullScreenAuxiliary (1<<8): follow the
      ; cursor onto other Spaces and over fullscreen windows.
      CocoaMessage(0, nsWin, "setCollectionBehavior:", 257)
      ; Transparent window: only the chip's rounded layer is painted, so its
      ; antialiased corners blend with what is underneath. The window shadow
      ; follows the painted shape (invalidateShadow after every relayout).
      CocoaMessage(0, nsWin, "setOpaque:", #NO)
      CocoaMessage(0, nsWin, "setBackgroundColor:", CocoaMessage(0, 0, "NSColor clearColor"))
      CocoaMessage(0, nsWin, "setHasShadow:", #YES)
      ; No explicit "non-activating" flag needed (unlike the Windows branch,
      ; which sets WS_EX_NOACTIVATE): AppKit's own NSWindow default
      ; -canBecomeKeyWindow returns NO for a borderless window with no title
      ; bar and no resize bar (this one — #PB_Window_BorderLess, no NSPanel),
      ; so a plain HideWindow() unhide here can't make it key or steal focus.

      Protected content.i = CocoaMessage(0, nsWin, "contentView")
      Protected r.NSRect
      r\size\width = 220 : r\size\height = 30
      ChipView = CocoaMessage(0, CocoaMessage(0, 0, "NSView alloc"), "initWithFrame:@", @r)
      If Not ChipView : ProcedureReturn : EndIf
      CocoaMessage(0, ChipView, "setWantsLayer:", #YES)
      Protected layer.i = CocoaMessage(0, ChipView, "layer")
      If layer
        Protected border.d = 1.0
        CocoaMessage(0, layer, "setBorderWidth:@", @border)
        CocoaMessage(0, layer, "setMasksToBounds:", #YES)
      EndIf
      CocoaMessage(0, content, "addSubview:", ChipView)

      If layer
        ; The selected tint: a pill under everything else.
        PillLayer = CocoaMessage(0, 0, "CALayer layer")
        If PillLayer
          CocoaMessage(0, layer, "insertSublayer:", PillLayer, "atIndex:", 0)
        EndIf
        ; The glyph: a stroked path, no fill, round caps and joins (lucide's).
        GlyphLayer = CocoaMessage(0, 0, "CAShapeLayer layer")
        If GlyphLayer
          Protected round.s = "round"
          CocoaMessage(0, GlyphLayer, "setFillColor:", 0)
          CocoaMessage(0, GlyphLayer, "setLineCap:$", @round)
          CocoaMessage(0, GlyphLayer, "setLineJoin:$", @round)
          CocoaMessage(0, layer, "addSublayer:", GlyphLayer)
        EndIf
      EndIf

      LabelField = MakeLabel()
      HintField  = MakeLabel()
    EndProcedure

    Procedure Draw()
      If Not ChipView : ProcedureReturn : EndIf
      Protected hint.s = HintOf(CurStyle)
      Protected h.i = L\height

      If LookDirty
        If LabelField : SetSystemFont(LabelField, L\fontSize, L\fontWeight) : EndIf
        If HintField : SetSystemFont(HintField, HintFontSize(), 400) : EndIf
        If GlyphLayer : UpdateGlyphPath() : EndIf
        LookDirty = #False
      EndIf

      Protected labelW.i = 0, hintW.i = 0
      If HintField
        If hint <> "" : hintW = FittingWidth(HintField, hint) : EndIf
        CocoaMessage(0, HintField, "setHidden:", Bool(hint = ""))
        CocoaMessage(0, HintField, "setTextColor:", NSColorOf(L\hintCol))
      EndIf
      If LabelField
        labelW = FittingWidth(LabelField, CurLabel)
        If labelW > LabelMax(hintW) : labelW = LabelMax(hintW) : EndIf
        If CurLabel = "" : labelW = 0 : EndIf
        CocoaMessage(0, LabelField, "setTextColor:", NSColorOf(L\fg))
      EndIf

      Protected w.i = BadgeWidth(labelW, hintW)
      If w <> CurW Or h <> CurH
        CurW = w : CurH = h
        ResizeWindow(BadgeWindow, #PB_Ignore, #PB_Ignore, w, h)
      EndIf
      SetFrame(ChipView, 0, 0, w, h)

      ; No implicit animation of any layer change (CATransaction).
      CocoaMessage(0, 0, "CATransaction begin")
      CocoaMessage(0, 0, "CATransaction setDisableActions:", #YES)
      Protected layer.i = CocoaMessage(0, ChipView, "layer")
      If layer
        Protected radius.d = L\radius
        CocoaMessage(0, layer, "setCornerRadius:@", @radius)
        CocoaMessage(0, layer, "setBackgroundColor:", CGColorOf(L\bg))
        CocoaMessage(0, layer, "setBorderColor:", CGColorOf(L\border))
      EndIf
      If PillLayer
        CocoaMessage(0, PillLayer, "setHidden:", Bool(Not L\hasPill))
        If L\hasPill
          Protected pr.NSRect
          pr\origin\x = #PillInsetX : pr\origin\y = #PillInsetY
          pr\size\width = w - 2 * #PillInsetX : pr\size\height = h - 2 * #PillInsetY
          CocoaMessage(0, PillLayer, "setFrame:@", @pr)
          CocoaMessage(0, PillLayer, "setCornerRadius:@", @radius)
          CocoaMessage(0, PillLayer, "setBackgroundColor:", CGColorOf(L\pill))
        EndIf
      EndIf
      Protected gs.i = Round(L\glyph, #PB_Round_Up)
      Protected px.i = Round(L\padX, #PB_Round_Nearest)
      If GlyphLayer
        Protected gr.NSRect
        gr\origin\x = px : gr\origin\y = (h - gs) / 2
        gr\size\width = L\glyph : gr\size\height = L\glyph
        CocoaMessage(0, GlyphLayer, "setFrame:@", @gr)
        CocoaMessage(0, GlyphLayer, "setStrokeColor:", CGColorOf(L\fg))
      EndIf
      CocoaMessage(0, 0, "CATransaction commit")
      SyncScale()

      ; Whole points only: text lands on the pixel grid at 1x and 2x.
      If LabelField
        Protected lh.i = FittingHeight(LabelField)
        SetFrame(LabelField, px + gs + #GlyphGap, (h - lh) / 2, labelW, lh)
      EndIf
      If HintField And hintW > 0
        ; Right-aligned in the badge, as the page's torn chip had it.
        Protected hh.i = FittingHeight(HintField)
        SetFrame(HintField, w - px - hintW, (h - hh) / 2, hintW, hh)
      EndIf

      CocoaMessage(0, WindowID(BadgeWindow), "invalidateShadow")
    EndProcedure

  CompilerElse
    ; ------------------------------------------------------ Windows / Linux --
    Global BadgeFont.i = 0, BadgeFontBold.i = -1
    CompilerIf #PB_Compiler_OS = #PB_OS_Linux
      Global BadgeCanvas.i = 0
    CompilerEndIf

    ; The font for the current weight (PureBasic fonts are regular or bold).
    Procedure EnsureFont()
      Protected bold.i = Bool(L\fontWeight >= 600)
      If BadgeFont And bold = BadgeFontBold : ProcedureReturn : EndIf
      If BadgeFont : FreeFont(BadgeFont) : BadgeFont = 0 : EndIf
      Protected flags.i = 0
      If bold : flags = #PB_Font_Bold : EndIf
      CompilerIf #PB_Compiler_OS = #PB_OS_Windows
        BadgeFont = LoadFont(#PB_Any, "Segoe UI", 12, flags)
      CompilerElse
        BadgeFont = LoadFont(#PB_Any, "DejaVu Sans", 12, flags)
      CompilerEndIf
      BadgeFontBold = bold
    EndProcedure

    ; Rounded-rect path via tangent arcs (PB VectorDrawing has no round-box
    ; primitive); r = 0 is a plain box.
    Procedure RoundRectPath(x.d, y.d, w.d, h.d, r.d)
      If r <= 0
        AddPathBox(x, y, w, h)
        ProcedureReturn
      EndIf
      MovePathCursor(x + r, y)
      AddPathArc(x + w, y, x + w, y + h, r)
      AddPathArc(x + w, y + h, x, y + h, r)
      AddPathArc(x, y + h, x, y, r)
      AddPathArc(x, y, x + w, y, r)
      ClosePath()
    EndProcedure

    ; lucide `square-terminal`, scaled from its 24×24 box to `size`, stroke 2.
    Procedure DrawTerminalGlyph(gx.d, gy.d, size.d, color.l)
      Protected k.d = size / 24.0
      VectorSourceColor(color)
      RoundRectPath(gx + 3 * k, gy + 3 * k, 18 * k, 18 * k, 2 * k)
      StrokePath(2 * k, #PB_Path_RoundCorner)
      MovePathCursor(gx + 7 * k, gy + 11 * k)
      AddPathLine(gx + 9 * k, gy + 9 * k)
      AddPathLine(gx + 7 * k, gy + 7 * k)
      StrokePath(2 * k, #PB_Path_RoundCorner | #PB_Path_RoundEnd)
      MovePathCursor(gx + 11 * k, gy + 13 * k)
      AddPathLine(gx + 15 * k, gy + 13 * k)
      StrokePath(2 * k, #PB_Path_RoundEnd)
    EndProcedure

    ; Fits the label into `maxW` (an ellipsis when cut). Needs a vector
    ; drawing in progress with the badge font set.
    Procedure.s FitLabel(label.s, maxW.d, *w.Double)
      Protected text.s = label
      *w\d = 0
      If text = "" : ProcedureReturn "" : EndIf
      *w\d = VectorTextWidth(text)
      If *w\d <= maxW : ProcedureReturn text : EndIf
      While Len(text) > 1
        text = Left(text, Len(text) - 1)
        *w\d = VectorTextWidth(text + Chr($2026))
        If *w\d <= maxW : Break : EndIf
      Wend
      ProcedureReturn text + Chr($2026)
    EndProcedure

    ; Label and hint widths for the current text, in logical units.
    Procedure MeasureText(*labelW.Double, *hintW.Double, *labelText.String, hint.s)
      *hintW\d = 0
      If hint <> ""
        If BadgeFont : VectorFont(FontID(BadgeFont), HintFontSize()) : EndIf
        *hintW\d = VectorTextWidth(hint)
      EndIf
      If BadgeFont : VectorFont(FontID(BadgeFont), L\fontSize) : EndIf
      *labelText\s = FitLabel(CurLabel, LabelMax(*hintW\d), *labelW)
    EndProcedure

    ; The chip in LOGICAL units; the caller has scaled the coordinates to the
    ; output's real pixels, so every edge and glyph is rasterised at full
    ; resolution. `rounded` = #False draws a plain rectangle.
    Procedure DrawChip(w.d, h.d, labelText.s, labelW.d, hint.s, hintW.d, rounded.i)
      Protected r.d = 0
      If rounded : r = L\radius : EndIf
      RoundRectPath(0.5, 0.5, w - 1, h - 1, r)
      VectorSourceColor(L\bg)
      FillPath(#PB_Path_Preserve)
      VectorSourceColor(L\border)
      StrokePath(1)
      If L\hasPill
        RoundRectPath(#PillInsetX, #PillInsetY, w - 2 * #PillInsetX, h - 2 * #PillInsetY, L\radius)
        VectorSourceColor(L\pill)
        FillPath()
      EndIf

      Protected gs.d = Round(L\glyph, #PB_Round_Up)
      Protected px.d = Round(L\padX, #PB_Round_Nearest)
      DrawTerminalGlyph(px, (h - gs) / 2, L\glyph, L\fg)

      If labelText <> ""
        If BadgeFont : VectorFont(FontID(BadgeFont), L\fontSize) : EndIf
        MovePathCursor(px + gs + #GlyphGap, (h - VectorTextHeight("Ag")) / 2)
        VectorSourceColor(L\fg)
        DrawVectorText(labelText)
      EndIf
      If hintW > 0
        If BadgeFont : VectorFont(FontID(BadgeFont), HintFontSize()) : EndIf
        MovePathCursor(w - px - hintW, (h - VectorTextHeight("Ag")) / 2)
        VectorSourceColor(L\hintCol)
        DrawVectorText(hint)
      EndIf
    EndProcedure

    Procedure InitPlatform()
      CompilerIf #PB_Compiler_OS = #PB_OS_Windows
        ; Per-pixel-alpha layered window (UpdateLayeredWindow, see Draw);
        ; click-through + no-activate; WS_EX_TRANSPARENT also removes the badge
        ; from WindowFromPoint hit tests. No SetLayeredWindowAttributes: once
        ; called, UpdateLayeredWindow fails on that window.
        Protected hwnd = WindowID(BadgeWindow)
        Protected exStyle = GetWindowLongPtr_(hwnd, #GWL_EXSTYLE)
        SetWindowLongPtr_(hwnd, #GWL_EXSTYLE, exStyle | #WS_EX_LAYERED | #WS_EX_TRANSPARENT | #WS_EX_NOACTIVATE | #WS_EX_TOOLWINDOW)
      CompilerElse
        BadgeCanvas = CanvasGadget(#PB_Any, 0, 0, 220, 30)
      CompilerEndIf
      EnsureFont()
    EndProcedure

    CompilerIf #PB_Compiler_OS = #PB_OS_Windows
      ; UpdateLayeredWindow wants premultiplied BGRA.
      Procedure Premultiply(img.i)
        If Not StartDrawing(ImageOutput(img)) : ProcedureReturn : EndIf
        Protected *buf = DrawingBuffer(), pitch.i = DrawingBufferPitch()
        Protected w.i = OutputWidth(), h.i = OutputHeight(), x.i, y.i, a.i
        Protected *p
        For y = 0 To h - 1
          For x = 0 To w - 1
            *p = *buf + y * pitch + x * 4
            a = PeekA(*p + 3)
            If a < 255
              PokeA(*p,     PeekA(*p)     * a / 255)
              PokeA(*p + 1, PeekA(*p + 1) * a / 255)
              PokeA(*p + 2, PeekA(*p + 2) * a / 255)
            EndIf
          Next
        Next
        StopDrawing()
      EndProcedure
    CompilerEndIf

    Procedure Draw()
      If Not BadgeWindow : ProcedureReturn : EndIf
      Protected hint.s = HintOf(CurStyle)
      EnsureFont()
      LookDirty = #False
      Protected labelW.Double, hintW.Double, labelText.String, w.i
      Protected h.i = L\height

      CompilerIf #PB_Compiler_OS = #PB_OS_Windows
        Protected s.d = DesktopResolutionX()
        If s <= 0 : s = 1.0 : EndIf
        ; Measure on a scratch image (text metrics in logical units).
        Protected scratch.i = CreateImage(#PB_Any, 4, 4, 32, #PB_Image_Transparent)
        If Not scratch : ProcedureReturn : EndIf
        If StartVectorDrawing(ImageVectorOutput(scratch))
          MeasureText(@labelW, @hintW, @labelText, hint)
          StopVectorDrawing()
        EndIf
        FreeImage(scratch)
        w = BadgeWidth(labelW\d, hintW\d)
        CurW = w : CurH = h

        Protected pw.i = Round(w * s, #PB_Round_Up), ph.i = Round(h * s, #PB_Round_Up)
        Protected img.i = CreateImage(#PB_Any, pw, ph, 32, #PB_Image_Transparent)
        If Not img : ProcedureReturn : EndIf
        If StartVectorDrawing(ImageVectorOutput(img))
          ScaleCoordinates(s, s)
          DrawChip(w, h, labelText\s, labelW\d, hint, hintW\d, #True)
          StopVectorDrawing()
        EndIf
        Premultiply(img)

        Protected hwnd = WindowID(BadgeWindow)
        Protected hdcScreen = GetDC_(0)
        Protected hdcMem = CreateCompatibleDC_(hdcScreen)
        Protected old = SelectObject_(hdcMem, ImageID(img))
        Protected size.SIZE, src.POINT, blend.BLENDFUNCTION
        size\cx = pw : size\cy = ph
        blend\BlendOp = #AC_SRC_OVER
        blend\SourceConstantAlpha = 255
        blend\AlphaFormat = #AC_SRC_ALPHA
        UpdateLayeredWindow_(hwnd, hdcScreen, 0, @size, hdcMem, @src, 0, @blend, #ULW_ALPHA)
        SelectObject_(hdcMem, old)
        DeleteDC_(hdcMem)
        ReleaseDC_(0, hdcScreen)
        FreeImage(img)
      CompilerElse
        If StartVectorDrawing(CanvasVectorOutput(BadgeCanvas))
          MeasureText(@labelW, @hintW, @labelText, hint)
          StopVectorDrawing()
        EndIf
        w = BadgeWidth(labelW\d, hintW\d)
        If w <> CurW Or h <> CurH
          CurW = w : CurH = h
          ResizeWindow(BadgeWindow, #PB_Ignore, #PB_Ignore, w, h)
          ResizeGadget(BadgeCanvas, 0, 0, w, h)
        EndIf
        If StartVectorDrawing(CanvasVectorOutput(BadgeCanvas))
          ; The canvas may be backed by more pixels than its logical size (a
          ; scaled display): draw in logical units scaled to the real ones.
          Protected k.d = VectorOutputWidth() / w
          If k <= 0 : k = 1.0 : EndIf
          ScaleCoordinates(k, k)
          DrawChip(w, h, labelText\s, labelW\d, hint, hintW\d, #False)
          StopVectorDrawing()
        EndIf
      CompilerEndIf
    EndProcedure
  CompilerEndIf

  ; --------------------------------------------------------------- shared --
  Procedure Init()
    If BadgeWindow : ProcedureReturn : EndIf
    ResolveLook(0)
    ; Invisible until the first Show(); parked far off-screen so the initial
    ; reveal never flashes at a stale position.
    BadgeWindow = OpenWindow(#PB_Any, -10000, -10000, 220, 30, "",
                             #PB_Window_BorderLess | #PB_Window_Invisible)
    If Not BadgeWindow
      BadgeWindow = 0
      ProcedureReturn
    EndIf
    StickyWindow(BadgeWindow, #True)
    InitPlatform()
  EndProcedure

  Procedure.i GetWindow()
    ProcedureReturn BadgeWindow
  EndProcedure

  Procedure.i CocoaWindowNumber()
    CompilerIf #PB_Compiler_OS = #PB_OS_MacOS
      If BadgeWindow
        ProcedureReturn CocoaMessage(0, WindowID(BadgeWindow), "windowNumber")
      EndIf
    CompilerEndIf
    ProcedureReturn 0
  EndProcedure

  Procedure.i IsVisible()
    ProcedureReturn Visible
  EndProcedure

  Procedure Show(icon.s, label.s, style.i, x.i, y.i)
    If Not BadgeWindow : ProcedureReturn : EndIf
    If icon <> CurIcon Or label <> CurLabel Or style <> CurStyle Or LookDirty Or Not Visible
      CurIcon = icon
      CurLabel = label
      CurStyle = style
      Draw()
    EndIf
    ResizeWindow(BadgeWindow, x + #OffsetX, y + #OffsetY, #PB_Ignore, #PB_Ignore)
    If Not Visible
      HideWindow(BadgeWindow, #False, #PB_Window_NoActivate)
      Visible = #True
    EndIf
  EndProcedure

  Procedure Move(x.i, y.i)
    If BadgeWindow And Visible
      ResizeWindow(BadgeWindow, x + #OffsetX, y + #OffsetY, #PB_Ignore, #PB_Ignore)
      CompilerIf #PB_Compiler_OS = #PB_OS_MacOS
        SyncScale()   ; the cursor may have carried it to a screen of another scale
      CompilerEndIf
    EndIf
  EndProcedure

  Procedure Hide()
    If BadgeWindow And Visible
      HideWindow(BadgeWindow, #True)
      Visible = #False
    EndIf
  EndProcedure
EndModule
