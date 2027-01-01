import LocDictCore

/// Creates the speech engines of the model catalog.
public enum Engines {
    /// The engine for a model of the catalog, or `nil` for an identifier the app does not know.
    ///
    /// Creating an engine loads nothing and starts nothing.
    public static func make(_ id: EngineID, store: ModelStore) throws -> (any SpeechEngine)? {
        if id == .apple { return AppleSpeechEngine() }
        if id == .cohereNano { return try CohereEngine(.nano, store: store) }
        if id == .cohereLarge { return try CohereEngine(.large, store: store) }
        if id == .parakeetUltra { return try ParakeetEngine(store: store) }
        return nil
    }
}
