import Foundation

struct ChannelPreset: Codable {
    var faderLevel: Float
    var blendMode: ChannelBlendMode
    var colorCorrection: ColorCorrection
    var transitionConfig: TransitionConfig
    var effectType: EffectType
    var effectIntensity: Float
    var effectParam2: Float = 0
    var effectExtraParams: [Float] = [0.5, 0.5, 0.5, 0.5]
    var keySettings: KeySettings
    var pipSettings: PIPSettings
    var lfo: LFOSettings = LFOSettings()
    var audioReact: AudioReactSettings = AudioReactSettings()
    var visualizerParams: VisualizerParams = VisualizerParams()
    var rotation: ChannelRotation = .auto
    var fitMode: ChannelFitMode = .fit

    // Custom decoder so old presets (saved before effectParam2/lfo/audioReact/
    // visualizerParams existed) still load — missing fields fall back to
    // defaults instead of failing the whole JSON.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        faderLevel = try c.decode(Float.self, forKey: .faderLevel)
        blendMode = try c.decode(ChannelBlendMode.self, forKey: .blendMode)
        colorCorrection = try c.decode(ColorCorrection.self, forKey: .colorCorrection)
        transitionConfig = try c.decode(TransitionConfig.self, forKey: .transitionConfig)
        effectType = try c.decode(EffectType.self, forKey: .effectType)
        effectIntensity = try c.decode(Float.self, forKey: .effectIntensity)
        effectParam2 = try c.decodeIfPresent(Float.self, forKey: .effectParam2) ?? 0
        effectExtraParams = try c.decodeIfPresent([Float].self, forKey: .effectExtraParams) ?? [0.5, 0.5, 0.5, 0.5]
        // Old presets may not have all 4 slots — pad with mid-values so the
        // shader's lookup is always safe.
        while effectExtraParams.count < 4 { effectExtraParams.append(0.5) }
        keySettings = try c.decode(KeySettings.self, forKey: .keySettings)
        pipSettings = try c.decode(PIPSettings.self, forKey: .pipSettings)
        lfo = try c.decodeIfPresent(LFOSettings.self, forKey: .lfo) ?? LFOSettings()
        audioReact = try c.decodeIfPresent(AudioReactSettings.self, forKey: .audioReact) ?? AudioReactSettings()
        visualizerParams = try c.decodeIfPresent(VisualizerParams.self, forKey: .visualizerParams) ?? VisualizerParams()
        rotation = try c.decodeIfPresent(ChannelRotation.self, forKey: .rotation) ?? .auto
        fitMode = try c.decodeIfPresent(ChannelFitMode.self, forKey: .fitMode) ?? .fill
    }

    init(faderLevel: Float, blendMode: ChannelBlendMode, colorCorrection: ColorCorrection,
         transitionConfig: TransitionConfig, effectType: EffectType, effectIntensity: Float,
         effectParam2: Float, effectExtraParams: [Float],
         keySettings: KeySettings, pipSettings: PIPSettings,
         lfo: LFOSettings, audioReact: AudioReactSettings, visualizerParams: VisualizerParams,
         rotation: ChannelRotation, fitMode: ChannelFitMode) {
        self.faderLevel = faderLevel
        self.blendMode = blendMode
        self.colorCorrection = colorCorrection
        self.transitionConfig = transitionConfig
        self.effectType = effectType
        self.effectIntensity = effectIntensity
        self.effectParam2 = effectParam2
        self.effectExtraParams = effectExtraParams
        self.keySettings = keySettings
        self.pipSettings = pipSettings
        self.lfo = lfo
        self.audioReact = audioReact
        self.visualizerParams = visualizerParams
        self.rotation = rotation
        self.fitMode = fitMode
    }
}

struct MixerPreset: Codable, Identifiable {
    var id = UUID()
    var name: String
    var channels: [ChannelPreset]
    var globalColorCorrection: ColorCorrection
    var crossfaderPosition: Float
    var bpm: Float
    var createdAt: Date = Date()
}

@Observable
final class PresetManager {
    private(set) var presets: [MixerPreset] = []
    private let savePath: URL

    init() {
        savePath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("wastemix_presets.json")
        load()
    }

    func save(preset: MixerPreset) {
        presets.append(preset)
        persist()
    }

    func delete(at offsets: IndexSet) {
        // Highest first, so removing one doesn't shift the ones still to go.
        for index in offsets.sorted(by: >) where index < presets.count {
            presets.remove(at: index)
        }
        persist()
    }

    func capture(from mixerState: MixerState, name: String, crossfaderPos: Float, bpm: Float) -> MixerPreset {
        let channelPresets = mixerState.channels.map { ch in
            ChannelPreset(
                faderLevel: ch.faderLevel,
                blendMode: ch.blendMode,
                colorCorrection: ch.colorCorrection,
                transitionConfig: ch.transitionConfig,
                effectType: ch.effectType,
                effectIntensity: ch.effectIntensity,
                effectParam2: ch.effectParam2,
                effectExtraParams: ch.effectExtraParams,
                keySettings: ch.keySettings,
                pipSettings: ch.pipSettings,
                lfo: ch.lfo,
                audioReact: ch.audioReact,
                visualizerParams: ch.visualizerParams,
                rotation: ch.rotation,
                fitMode: ch.fitMode
            )
        }
        return MixerPreset(
            name: name,
            channels: channelPresets,
            globalColorCorrection: mixerState.globalColorCorrection,
            crossfaderPosition: crossfaderPos,
            bpm: bpm
        )
    }

    func apply(_ preset: MixerPreset, to mixerState: MixerState) {
        for (i, cp) in preset.channels.enumerated() where i < mixerState.channels.count {
            let ch = mixerState.channels[i]
            // Stop any running transition, or it would overwrite the level
            // we're about to restore. TransitionEngine drops it next frame.
            ch.isTransitioning = false
            ch.transitionProgress = 0
            ch.faderLevel = cp.faderLevel
            ch.blendMode = cp.blendMode
            ch.colorCorrection = cp.colorCorrection
            ch.transitionConfig = cp.transitionConfig
            ch.effectType = cp.effectType
            ch.effectIntensity = cp.effectIntensity
            ch.effectParam2 = cp.effectParam2
            ch.effectExtraParams = cp.effectExtraParams
            ch.keySettings = cp.keySettings
            ch.pipSettings = cp.pipSettings
            ch.lfo = cp.lfo
            ch.audioReact = cp.audioReact
            ch.visualizerParams = cp.visualizerParams
            ch.rotation = cp.rotation
            ch.fitMode = cp.fitMode
        }
        mixerState.globalColorCorrection = preset.globalColorCorrection
        // Put the crossfader handle where it was saved. The fader levels above
        // already include its effect; with the handle left elsewhere, touching
        // it made the levels jump.
        mixerState.crossfaderPos = max(0, min(1, preset.crossfaderPosition))
        // The levels RECALL would restore belong to the look just replaced.
        mixerState.preFadeLevels = nil
        mixerState.isBlackedOut = false
    }

    private func persist() {
        do {
            // Atomic: a crash or full disk mid-write can't leave half a file.
            try JSONEncoder().encode(presets).write(to: savePath, options: .atomic)
        } catch {
            NSLog("[PresetManager] save failed: %@", error.localizedDescription)
        }
    }

    /// Decodes one preset, or nil if that preset can't be read, so a single
    /// bad entry doesn't take the rest of the list with it.
    private struct Lossy: Decodable {
        let preset: MixerPreset?
        init(from decoder: Decoder) throws {
            preset = try? MixerPreset(from: decoder)
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: savePath) else { return }
        let entries = try? JSONDecoder().decode([Lossy].self, from: data)
        presets = entries?.compactMap(\.preset) ?? []
        if entries == nil || presets.count != entries?.count {
            // The next save rewrites the file, so keep the original aside
            // rather than losing what we couldn't read.
            let backup = savePath.deletingPathExtension()
                .appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970)).json")
            try? data.write(to: backup, options: .atomic)
            NSLog("[PresetManager] some presets couldn't be read; original kept at %@", backup.lastPathComponent)
        }
    }
}
