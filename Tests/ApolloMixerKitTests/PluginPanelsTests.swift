@testable import ApolloMixerKit
import Testing

private func params(_ names: [String]) -> [(index: Int, name: String)] {
    names.enumerated().map { ($0.offset, $0.element) }
}

/// Names captured from an Apollo Twin X Gen 2 (UAD 11).
private let ua1176SE = params(["Input", "Output", "Attack", "Release", "Ratio", "Meter", "Power"])
private let pultecLegacy = params(["LF Boost", "LF Atten", "Low Freq", "HF Q", "HF Boost", "High Freq", "HF Atten", "HF Atten Freq", "Power", "Enable"])
private let century = params(["Input Select", "Low Cut", "Phase", "Pad", "Gain", "Level", "High Shelf", "Mid Freq", "Mid Gain", "Low Shelf", "EQ In", "Compression", "GR In", "Output", "Power"])

@Test func panel1176MatchesByName() throws {
    let binding = try #require(PluginPanels.binding(effectName: "UAD UA 1176SE Legacy", isUnison: false, parameters: ua1176SE))
    #expect(binding.id == "1176")
    #expect(binding.index("input") == 0)
    #expect(binding.index("ratio") == 4)
    #expect(binding.index("meter") == 5)
    #expect(binding.index("mix") == nil)
    // Power is in the window header, not on the panel and not in "more".
    #expect(binding.extras.isEmpty)
}

@Test func panel1176CollectionOrderAndExtras() throws {
    // Different order and extra parameters, as in Collection versions: matching by name.
    let rev = params(["Power", "Ratio", "Attack", "Release", "Input", "Output", "Meter Mode", "Mix", "Sidechain HPF"])
    let binding = try #require(PluginPanels.binding(effectName: "UAD UA 1176 Rev A", isUnison: false, parameters: rev))
    #expect(binding.index("ratio") == 1)
    #expect(binding.index("input") == 4)
    #expect(binding.index("meter") == 6)
    #expect(binding.index("mix") == 7)
    #expect(binding.extras == [8])
}

@Test func panelPultecLegacy() throws {
    let binding = try #require(PluginPanels.binding(effectName: "UAD Pultec EQP-1A Legacy", isUnison: false, parameters: pultecLegacy))
    #expect(binding.id == "eqp1a")
    #expect(binding.index("lfFreq") == 2)
    #expect(binding.index("hfQ") == 3)
    #expect(binding.index("hfAtten") == 6)
    // "HF Atten Freq" must not end up in "HF Atten", and vice versa.
    #expect(binding.index("hfAttenFreq") == 7)
    #expect(binding.index("enable") == 9)
    #expect(binding.extras.isEmpty)
}

@Test func panelLA2AVariants() throws {
    let legacy = params(["Gain", "Peak Reduct", "Comp/Limit", "Meter", "Power"])
    let a = try #require(PluginPanels.binding(effectName: "UAD Teletronix LA-2A Legacy", isUnison: false, parameters: legacy))
    #expect(a.index("peakReduction") == 1)
    #expect(a.index("mode") == 2)
    let collection = params(["Peak Reduction", "Gain", "Limit", "Emphasis", "Mix", "Meter"])
    let b = try #require(PluginPanels.binding(effectName: "UAD Teletronix LA-2A Gray", isUnison: false, parameters: collection))
    #expect(b.index("gain") == 1)
    #expect(b.index("peakReduction") == 0)
    #expect(b.index("emphasis") == 3)
    #expect(b.extras.isEmpty)
}

@Test func panelUnisonCentury() throws {
    let binding = try #require(PluginPanels.binding(effectName: "UAD Century Tube Channel Strip", isUnison: true, parameters: century))
    #expect(binding.id == "unison")
    #expect(binding.index("inputSelect") == 0)
    #expect(binding.index("gain") == 4)
    #expect(binding.index("level") == 5)
    #expect(binding.index("output") == 13)
    // EQ and compressor go in a grid below the panel.
    #expect(binding.extras == [6, 7, 8, 9, 10, 11, 12])
    // The same plugin not in the Unison slot — no panel.
    #expect(PluginPanels.binding(effectName: "UAD Century Tube Channel Strip", isUnison: false, parameters: century) == nil)
}

@Test func panelFallsBackToGrid() {
    // Required parameters are missing — a grid.
    #expect(PluginPanels.binding(effectName: "UAD UA 1176SE Legacy", isUnison: false, parameters: params(["Input", "Output", "Power"])) == nil)
    // A foreign plugin and the LA-6176 (not a 1176) — a grid.
    #expect(PluginPanels.binding(effectName: "UAD RealVerb-Pro", isUnison: false, parameters: ua1176SE) == nil)
    #expect(PluginPanels.binding(effectName: "UAD LA-6176 Channel Strip", isUnison: false, parameters: ua1176SE) == nil)
    #expect(PluginPanels.binding(effectName: "", isUnison: false, parameters: ua1176SE) == nil)
}

@Test func nameNormalization() {
    #expect(PluginPanels.normalize("Comp/Limit") == "complimit")
    #expect(PluginPanels.normalize("HF Atten Freq") == "hfattenfreq")
    #expect(PluginPanels.normalize("Pultec EQP-1A") == "pulteceqp1a")
}
