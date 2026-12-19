import SwiftUI

enum SceneEffectCategory: String, CaseIterable {
    case all = "動き"
    case sway = "揺れ"
    case water = "水"
    case puppet = "パペット"
    case motion = "流れ・回転・明滅"
    case image = "画像エフェクト"
    case advanced = "細かく設定できる動き"

    func includes(_ kind: SceneEffectKind) -> Bool {
        switch self {
        case .all: true
        case .sway: [.shake, .sway, .swing].contains(kind)
        case .water: [.waves, .ripple, .waterFlow].contains(kind)
        case .puppet: kind == .puppet
        case .motion: [.scroll, .drift, .cloudMotion, .spin, .twirl, .pulse].contains(kind)
        case .advanced: kind.runsOnRealTime
        case .image: false
        }
    }
}

extension SceneEditorView {
    func openEffectGallery() {
        galleryEffects = true
        gallerySearch = ""
        effectCategory = .all
        showsGallery = true
    }

    func sceneWorkspaceBar(layer: SceneLayer?) -> some View {
        HStack(spacing: 10) {
            if finishing {
                Label(model.localizedString("完成プレビュー"), systemImage: "display")
                Spacer()
                Button(model.localizedString("編集に戻る")) { finishing = false }
                    .keyboardShortcut(.cancelAction)
                Button(model.localizedString("完了")) {
                    model.flushSceneSave(path: path)
                    guard model.sceneSaveFailures[path] == nil else { return }
                    model.bakeSceneNowIfPending(path: path)
                    NSApp.keyWindow?.performClose(nil)
                }
                .disabled(model.sceneSaveFailures[path] != nil || model.scenesSaving
                    .contains(path))
            } else if scenePreviewController.isComparing {
                Label(model.localizedString("記録した状態を表示中"), systemImage: "eye")
                Picker(model.localizedString("記録と比べる"), selection: $comparisonIndex) {
                    ForEach(
                        (model.sceneComparisonSnapshots[path] ?? []).indices,
                        id: \.self
                    ) { index in
                        Text(index == 0 ? model.localizedString("最新の記録") : "#\(index + 1)")
                            .tag(index)
                    }
                }.pickerStyle(.segmented).fixedSize()
                Spacer()
                if let snapshot = model.sceneComparisonSnapshots[path]?.dropFirst(comparisonIndex)
                    .first
                {
                    Button(model.localizedString("この状態に戻す")) {
                        model.updateScene(snapshot, path: path, coalescing: false)
                        scenePreviewController.isComparing = false
                    }
                }
                Button(model.localizedString("編集に戻る")) { scenePreviewController.isComparing = false
                }
                .keyboardShortcut(.cancelAction)
            } else {
                Toggle(isOn: $showsGallery) {
                    Label(model.localizedString("動きの見本帳"), systemImage: "sidebar.left")
                }.labelStyle(.iconOnly).help(model.localizedString("動きの見本帳"))
                Toggle(isOn: $showsTracks) { Label(
                    model.localizedString("時間軸"),
                    systemImage: "timeline.selection"
                ) }
                .disabled(sceneEditorTool != nil)
                Spacer()
                if let layer {
                    if sceneEditorTool == nil { Label(
                        model.localizedString("選択・移動"),
                        systemImage: "cursorarrow"
                    ).foregroundStyle(.secondary) }
                    Text(layer.name).lineLimit(1).truncationMode(.middle)
                    if layer.isLocked {
                        Image(systemName: "lock.fill")
                            .accessibilityLabel(model.localizedString("ロック"))
                    }
                }
                Spacer()
                Toggle(isOn: $showsInspector) { Label(
                    model.localizedString("インスペクタ"),
                    systemImage: "sidebar.right"
                ) }
                Button {
                    endSceneEditorTool()
                    selectedSceneKeyframeID = nil
                    finishing = true
                } label: { Label(model.localizedString("完成プレビュー"), systemImage: "display") }
                    .buttonStyle(.borderedProminent).disabled(reviewing)
            }
        }
        .toggleStyle(.button).labelStyle(.titleAndIcon)
        .onChange(of: galleryEffects) { _ in gallerySearch = "" }
        .padding(.horizontal, 14).frame(height: 44)
    }

    var sceneToolRail: some View {
        VStack(spacing: 8) {
            Button {
                endSceneEditorTool()
                showsGallery = false
            } label: { Image(systemName: "cursorarrow") }
                .iconHelp(model.localizedString("選択・移動"))
                .disabled(reviewing)
            Divider().padding(.horizontal, 6)
            galleryTab(effects: false, symbol: "wand.and.stars", title: "見本を試す")
            galleryTab(effects: true, symbol: "waveform.path", title: "動きを追加")
                .disabled(reviewing)
            Divider().padding(.horizontal, 6)
            Button { scenePreviewController.zoom(to: scenePreviewController.zoom * 1.5) } label: {
                Image(systemName: "plus.magnifyingglass")
            }.iconHelp(model.localizedString("拡大表示"))
            Button { scenePreviewController.zoom(to: scenePreviewController.zoom / 1.5) } label: {
                Image(systemName: "minus.magnifyingglass")
            }.iconHelp(model.localizedString("縮小表示"))
            Button { scenePreviewController.resetView() } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
            }.iconHelp(model.localizedString("全体を表示"))
            Spacer()
        }.buttonStyle(.borderless).font(.system(size: 16)).padding(.vertical, 12).frame(width: 44)
    }

    private func galleryTab(effects: Bool, symbol: String, title: String) -> some View {
        let active = showsGallery && galleryEffects == effects
        return Button {
            galleryEffects = effects
            showsGallery = !active
        } label: {
            Image(systemName: symbol).frame(width: 32, height: 32)
                .foregroundStyle(active ? Color.accentColor : Color.primary)
                .background(
                    active ? Color.accentColor.opacity(0.18) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6)
                )
        }.iconHelp(model.localizedString(title))
            .accessibilityAddTraits(active ? .isSelected : [])
    }

    var desktopChrome: some View {
        VStack {
            HStack {
                Image(systemName: "apple.logo")
                Text("Finder").bold()
                Spacer()
                Image(systemName: "wifi")
                Image(systemName: "battery.75")
                Text(Date.now, style: .time)
            }.padding(.horizontal, 12).frame(height: 23).background(.thinMaterial)
            Spacer()
            HStack {
                ForEach(
                    [
                        "face.smiling",
                        "safari",
                        "message.fill",
                        "envelope.fill",
                        "photo",
                        "calendar",
                        "gearshape.fill",
                        "trash"
                    ],
                    id: \.self
                ) {
                    Image(systemName: $0).font(.title2).frame(width: 32, height: 32)
                }
            }.padding(6).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                .padding(6)
        }.allowsHitTesting(false).accessibilityHidden(true)
    }

    func sceneTracks(document: SceneDocument, selectedID: UUID?) -> some View {
        let loop = Double(document.loopSeconds)
        return ScrollView {
            TimelineView(.animation(
                minimumInterval: 0.05,
                paused: !scenePreviewController.isPlaying || !scenePreviewController
                    .isWindowVisible || selectedSceneKeyframeID != nil
            )) { _ in
                LazyVStack(spacing: 2) {
                    ForEach(document.layers.reversed()) { layer in
                        HStack {
                            Button {
                                selectSceneLayer(layer.id)
                                showsInspector = true
                                inspectorTab = .layer
                            } label: {
                                Label(layer.name, systemImage: sceneLayerSymbol(layer)).lineLimit(1)
                                    .frame(
                                        width: 156,
                                        alignment: .leading
                                    )
                            }.buttonStyle(.borderless)
                            SceneTimelineTrack(
                                loopSeconds: loop,
                                time: scenePreviewController.time
                                    .truncatingRemainder(dividingBy: loop),
                                keyframes: layer.isKeyframed ? layer.keyframes : [],
                                selectedKeyframeID: selectedSceneKeyframeID,
                                isEnabled: !layer.isLocked,
                                onSeek: {
                                    selectedSceneKeyframeID = nil; scenePreviewController
                                        .seek(to: $0)
                                },
                                onSelectKeyframe: {
                                    selectSceneLayer(layer.id); selectedSceneKeyframeID = $0
                                },
                                onMoveKeyframe: { id, phase in
                                    setSceneKeyframeTime(
                                        phase,
                                        keyframeID: id,
                                        path: path,
                                        layerID: layer.id
                                    )
                                    scenePreviewController.seek(to: phase * loop)
                                }
                            )
                        }.padding(.horizontal, 12).frame(height: 25)
                            .background(layer.id == selectedID ? Color.accentColor
                                .opacity(0.15) : .clear)
                    }
                }
            }
        }
    }

    func sceneGallery(layer: SceneLayer?) -> some View {
        let kinds = SceneEffectKind.allCases
            .filter {
                $0 != .shader && effectCategory.includes($0) &&
                    (gallerySearch.isEmpty || sceneEffectName($0)
                        .localizedCaseInsensitiveContains(gallerySearch))
            }
        let images = SceneBuiltInEffect.allCases
            .filter {
                (effectCategory == .all || effectCategory == .image) &&
                    (gallerySearch.isEmpty || model.localizedString($0.title)
                        .localizedCaseInsensitiveContains(gallerySearch))
            }
        let presets = ScenePreset.BuiltIn.allCases.filter {
            gallerySearch.isEmpty || ScenePreset.builtIn($0, localize: model.localizedString).name
                .localizedCaseInsensitiveContains(gallerySearch) || model
                .localizedString(ScenePreset.summary(of: $0))
                .localizedCaseInsensitiveContains(gallerySearch)
        }
        let saved = (model.userScenePresets ?? [])
            .filter {
                gallerySearch.isEmpty || $0.name.localizedCaseInsensitiveContains(gallerySearch)
            }
        let noResults = galleryEffects ? kinds.isEmpty && images.isEmpty : presets.isEmpty && saved
            .isEmpty
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(model.localizedString(galleryEffects ? "動きを追加" : "見本を試す")).font(.headline)
                Spacer()
                Button { showsGallery = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).iconHelp(model.localizedString("閉じる"))
            }.frame(height: 34)
            TextField(model.localizedString("検索"), text: $gallerySearch)
                .textFieldStyle(.roundedBorder)
            if galleryEffects {
                Picker(model.localizedString("種類"), selection: $effectCategory) {
                    ForEach(SceneEffectCategory.allCases, id: \.self) { category in
                        Text(model.localizedString(category.rawValue)).tag(category)
                    }
                }
            }
            if layer?.isLocked != false || (!galleryEffects && layer?.kind != .image) {
                Text(model.localizedString("ロックしていない画像レイヤーを選ぶと、プリセットを使えます"))
                    .fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 132), spacing: 8)],
                    spacing: 14
                ) {
                    if noResults {
                        Text(model.localizedString("該当する動きがありません"))
                    }
                    if galleryEffects {
                        ForEach(kinds, id: \.self) { kind in
                            let name = sceneEffectName(kind)

                            SceneSample(name: name, kind: kind) {
                                if let layer, let effect = model.makeSceneEffect(kind, path: path) {
                                    insertEffect(effect, layer: layer)
                                }
                            }
                        }
                        ForEach(images) { item in
                            let name = model.localizedString(item.title)

                            SceneSample(name: name, imageEffect: item) {
                                if let layer { insertEffect(item.makeEffect(), layer: layer) }
                            }
                        }
                    } else {
                        ForEach(presets, id: \.self) { kind in
                            let preset = ScenePreset.builtIn(kind, localize: model.localizedString)
                            let summary = model.localizedString(ScenePreset.summary(of: kind))

                            SceneSample(
                                name: preset.name,
                                preset: kind,
                                active: model.scenePresetTrial?.preset.builtIn == kind
                            ) {
                                if let layer { tryScenePreset(preset, layer: layer, path: path) }
                            }.help(summary)
                        }
                        ForEach(saved) { preset in
                            Button(preset.name) { if let layer { tryScenePreset(
                                preset,
                                layer: layer,
                                path: path
                            ) } }
                        }
                    }
                }.padding(.vertical, 3)
            }
            .disabled(layer?
                .isLocked != false || (!galleryEffects && layer?.kind != .image) ||
                (galleryEffects && reviewing))
        }.padding(.horizontal, 10)
    }

    private func insertEffect(_ effect: SceneEffect, layer: SceneLayer) {
        endSceneEditorTool()
        updateSceneLayerEffects(path: path, layerID: layer.id) { $0.append(effect) }
        selectedSceneEffectID = effect.id
        inspectorTab = .motion
        showsInspector = true
        showsGallery = false
    }
}

private struct SceneSample: View {
    let name: String
    var kind: SceneEffectKind?
    var preset: ScenePreset.BuiltIn?
    var imageEffect: SceneBuiltInEffect?
    var active = false
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                TimelineView(.animation(
                    minimumInterval: 1 / 24,
                    paused: reduced || !(hovered || active)
                )) { tick in
                    Canvas { context, size in
                        let t = reduced || !(hovered || active) ? 0.4 : tick.date
                            .timeIntervalSinceReferenceDate
                        draw(&context, size, t)
                    }
                }.frame(width: 132, height: 52)
                    .background(LinearGradient(
                        colors: [.indigo, .purple.opacity(0.7), .orange],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(
                        active || hovered ? Color.accentColor : .clear,
                        lineWidth: 3
                    ))
                    .overlay(alignment: .topTrailing) {
                        if active {
                            Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette)
                                .foregroundStyle(.white, Color.accentColor).padding(4)
                        }
                    }
                Text(name).lineLimit(1).frame(width: 132)
            }
        }.accessibilityAddTraits(active ? .isSelected : []).buttonStyle(.plain)
            .onHover { hovered = $0 }.help(name)
    }

    private func drawLandscape(
        _ c: inout GraphicsContext,
        preset: ScenePreset.BuiltIn,
        phase: Double
    ) {
        let sky: [Color] = switch preset {
        case .depthFireflies: [Color(red: 0.04, green: 0.09, blue: 0.21), .teal]
        case .hairSway: [.orange, .yellow]
        case .waterSurface: [.blue, .cyan]
        case .driftingClouds: [.indigo, .orange]
        case .cherryBlossoms: [.purple, .pink.opacity(0.5)]
        case .fallingSnow: [.indigo, .mint]
        }
        c.fill(
            Path(CGRect(x: 0, y: 0, width: 132, height: 52)),
            with: .linearGradient(
                Gradient(colors: sky),
                startPoint: .zero,
                endPoint: CGPoint(x: 0, y: 52)
            )
        )
        c.fill(
            Path(ellipseIn: CGRect(x: 86, y: 8, width: 19, height: 19)),
            with: .color(.white.opacity(0.85))
        )
        for j in 0 ..< 3 {
            var ridge = Path()
            ridge.move(to: CGPoint(x: 0, y: 52))
            for x in stride(from: 0, through: 132, by: 3) {
                let offset = Double(x) * 0.063 + Double(j) * 2
                let y = 28.0 + Double(j) * 7 + 7 * sin(offset) + 3 * cos(offset * 2)
                ridge.addLine(to: CGPoint(x: Double(x), y: y))
            }
            ridge.addLine(to: CGPoint(x: 132, y: 52))
            c.fill(ridge, with: .color(.black.opacity(0.24)))
        }
        for j in 0 ..< 16 {
            let f = Double(j)
            if preset == .hairSway {
                let x = f * 4.5
                var strand = Path()
                strand.move(to: CGPoint(x: x, y: 53))
                strand.addQuadCurve(
                    to: CGPoint(x: x + sin(phase + f / 6) * 13, y: 8 + cos(f * 8) * 6),
                    control: CGPoint(x: x + 6, y: 25)
                )
                c.stroke(strand, with: .color(.black.opacity(0.65)), lineWidth: 2)
            } else if preset == .waterSurface {
                let x = (f * 39 + phase * 5).truncatingRemainder(dividingBy: 145) - 13
                c.fill(
                    Path(ellipseIn: CGRect(x: x, y: 31 + f * 1.3, width: 17, height: 1.5)),
                    with: .color(.white.opacity(0.8))
                )
            } else if preset == .driftingClouds {
                let x = (f * 41 + phase * 4).truncatingRemainder(dividingBy: 168) - 36
                c.fill(
                    Path(ellipseIn: CGRect(x: x, y: 11 + cos(f * 3) * 5, width: 36, height: 8)),
                    with: .color(.white.opacity(0.55))
                )
            }
        }
    }

    private func draw(_ c: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        let w = size.width
        let h = size.height
        let phase = t * 3
        if let preset {
            drawLandscape(&c, preset: preset, phase: phase)
            if preset == .hairSway || preset == .driftingClouds || preset ==
                .waterSurface { return }
        }
        if let imageEffect {
            let symbols: [SceneBuiltInEffect: String] = [
                .blur: "drop.fill",
                .colorAdjust: "camera.filters",
                .glitch: "waveform",
                .glow: "sun.max.fill",
                .pixelate: "square.grid.3x3.fill",
                .chromaticAberration: "circle.hexagongrid.fill"
            ]
            c.draw(
                Image(systemName: symbols[imageEffect]!).resizable(),
                in: CGRect(x: 51, y: 11, width: 30, height: 30)
            )
            return
        }
        for i in 0 ..< 28 {
            let f = Double(i)
            let u = f / 27
            var x = 12 + u * (w - 24)
            var y = h / 2 + sin(u * 7 - phase) * 10
            var radius = 2.0
            var color = Color.white
            switch (preset, kind) {
            case (.fallingSnow, _), (.cherryBlossoms, _), (.depthFireflies, _):
                x = (f * 73).truncatingRemainder(dividingBy: w) + sin(phase + f) * 5
                y = (f * 31 + t * (preset == .depthFireflies ? 4 : 20))
                    .truncatingRemainder(dividingBy: h)
                radius = 0.7 + f.truncatingRemainder(dividingBy: 3) * 0.7
                color = preset == .depthFireflies ? .yellow : preset == .cherryBlossoms ? Color(
                    red: 1,
                    green: 0.78,
                    blue: 0.86
                ) : .white
            case (_, .sway), (_, .swing), (_, .axisSwing), (_, .puppet):
                x = w / 2 + u * sin(phase - (kind == .swing ? 0 : u)) * 28
                y = 4 + u * 44
            case (_, .waterFlow), (_, .flowMap):
                x = (x + t * 44).truncatingRemainder(dividingBy: w)
                y = 10 + Double(i % 3) * 15 + sin(x / 16) * 4
                radius = 1.2 + u * 2
            case (_, .scroll), (_, .uvScroll):
                x = (x + t * 32).truncatingRemainder(dividingBy: w)
                y = 26 + 12 * sin(u * 13)
            case (_, .drift), (_, .cloudMotion):
                x = (x + t * 32).truncatingRemainder(dividingBy: w)
                y = 26 + sin(f * 34) * 8
                radius = 4
            case (_, .ripple), (_, .normalRipples):
                let ring = (phase * 0.13).truncatingRemainder(dividingBy: 1)
                x = w / 2 + cos(u * .pi * 2) * (20 + 30 * ring)
                y = h / 2 + sin(u * .pi * 2) * (8 + 12 * ring)
            case (_, .spin), (_, .twirl):
                x = w / 2 + cos(phase + f * 0.4) * u * 26
                y = h / 2 + sin(phase + f * 0.4) * u * 22
            case (_, .shake), (_, .flowShake):
                x += sin(phase * 4) * 6
                y = 26 + cos(phase * 5) * 6
            case (_, .pulse), (_, .pulseBlend), (_, .opacityMask):
                radius = 2 + sin(phase + u * 4)
            default: break
            }
            c.fill(
                Path(ellipseIn: CGRect(
                    x: x - radius,
                    y: y - radius,
                    width: 2 * radius,
                    height: 2 * radius
                )),
                with: .color(color)
            )
        }
    }
}

struct ScenePanelDivider: View {
    let title: String
    let size: Double
    let limit: ClosedRange<Double>
    @Binding var translation: Double
    @Binding var saved: Double
    var axis: Axis = .horizontal
    var trailing = false
    @State private var hovering = false

    private func commit(_ value: Double) {
        saved = min(max(value, limit.lowerBound), limit.upperBound)
    }

    var body: some View {
        let highlighted = hovering || translation != 0
        let horizontal = axis == .horizontal
        let thickness: CGFloat = highlighted ? 2 : 1
        Rectangle()
            .fill(highlighted ? Color.blue : Color(nsColor: .separatorColor))
            .frame(width: horizontal ? thickness : nil, height: horizontal ? nil : thickness)
            .frame(width: horizontal ? 10 : nil, height: horizontal ? nil : 10)
            .contentShape(Rectangle())
            .overlay {
                SceneResizeHandle(axis: axis) { delta, finished in
                    if finished {
                        translation = 0
                        commit(size + (trailing ? -delta : delta))
                    } else {
                        translation = delta
                    }
                }
            }
            .onHover { hovering = $0 }
            .onDisappear { translation = 0 }
            .accessibilityElement()
            .accessibilityLabel(title)
            .accessibilityValue("\(Int(size)) pt")
            .accessibilityAdjustableAction { direction in
                commit(size + (direction == .increment ? 10 : -10))
            }
            .frame(width: horizontal ? 1 : nil, height: horizontal ? nil : 1)
            .zIndex(1)
    }
}

private struct SceneResizeHandle: NSViewRepresentable {
    let axis: Axis
    let resize: (Double, Bool) -> Void

    func makeNSView(context _: Context) -> Handle {
        Handle()
    }

    func updateNSView(_ view: Handle, context _: Context) {
        view.axis = axis
        view.resize = resize
    }

    final class Handle: NSView {
        var resize: ((Double, Bool) -> Void)?
        var axis: Axis = .horizontal
        private var origin = CGPoint.zero

        private func delta(_ event: NSEvent) -> Double {
            let point = event.locationInWindow
            return axis == .horizontal ? point.x - origin.x : point.y - origin.y
        }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: axis == .horizontal ? .resizeLeftRight : .resizeUpDown)
        }

        override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
            true
        }

        override func mouseDown(with event: NSEvent) {
            // The handle moves during the drag, so measure in window coordinates.
            origin = event.locationInWindow
        }

        override func mouseDragged(with event: NSEvent) {
            resize?(delta(event), false)
        }

        override func mouseUp(with event: NSEvent) {
            resize?(delta(event), true)
        }
    }
}
