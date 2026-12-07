//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// ACPConfigOptions.swift
//

import Foundation

/// One `select`-type session config option in an ACP `session/new`,
/// `session/load`, or `session/set_config_option` response (the ACP spec's
/// "Session Config Options": clients render them as selectors).
public struct ACPConfigOption: Encodable, Sendable {
    let id: String
    let name: String
    let description: String?
    let category: String
    /// Always `"select"`; boolean options need a client capability.
    let type: String
    let currentValue: String
    let options: [ACPConfigSelectOption]

    init(
        id: String,
        name: String,
        description: String? = nil,
        category: String,
        currentValue: String,
        options: [ACPConfigSelectOption]
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.category = category
        self.type = "select"
        self.currentValue = currentValue
        self.options = options
    }

    enum CodingKeys: String, CodingKey {
        case id, name, description, category, type
        case currentValue = "currentValue"
        case options
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(description, forKey: .description)
        try container.encode(category, forKey: .category)
        try container.encode(type, forKey: .type)
        try container.encode(currentValue, forKey: .currentValue)
        try container.encode(options, forKey: .options)
    }
}

/// One selectable value of an ``ACPConfigOption``.
public struct ACPConfigSelectOption: Encodable, Sendable {
    let value: String
    let name: String
    let description: String?

    init(value: String, name: String, description: String? = nil) {
        self.value = value
        self.name = name
        self.description = description
    }

    enum CodingKeys: String, CodingKey {
        case value, name, description
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(value, forKey: .value)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(description, forKey: .description)
    }
}

/// Builds the `configOptions` list Terrapin advertises: a `model` selector
/// (the server's available models, defaulting to the configured one) and a
/// `thought_level` selector (the configured reasoning levels, when any).
/// `select` options need no client capability negotiation, so they are sent
/// to every client; older clients ignore the unknown response field.
public enum ACPConfigOptions {
    /// The id of the model selector option.
    public static let modelOptionID = "model"
    /// The id of the reasoning-level selector option (the ACP category of
    /// the same name).
    public static let reasoningOptionID = "thought_level"
    /// The level value that means "no extended reasoning": it is offered as
    /// is and sent to the server as the effort `none`.
    public static let reasoningNone = "none"

    /// The model selector's available values: the catalog when it has any,
    /// otherwise just the configured default.
    public static func effectiveModels(availableModels: [String], defaultModel: String) -> [String] {
        availableModels.isEmpty ? [defaultModel] : availableModels
    }

    /// Builds the advertised options. A stored model selection that is no
    /// longer valid (e.g. the server stopped offering the model) falls back
    /// to the default, so the model `currentValue` is always a listed
    /// option. An unselected reasoning level advertises an empty
    /// `currentValue` ("unspecified"): no reasoning-effort parameter is
    /// sent for the session until the user picks one, and clients render an
    /// empty current value as no selection.
    public static func make(
        availableModels: [String],
        defaultModel: String,
        selectedModel: String?,
        reasoningLevels: [String],
        selectedReasoningLevel: String?
    ) -> [ACPConfigOption] {
        var options: [ACPConfigOption] = []

        // The configured default is always offered, even when the server's
        // catalog omits it, so `currentValue` is always a listed option.
        var models = effectiveModels(availableModels: availableModels, defaultModel: defaultModel)
        if !models.contains(defaultModel) {
            models.insert(defaultModel, at: 0)
        }
        let currentModel: String
        if let selectedModel, models.contains(selectedModel) {
            currentModel = selectedModel
        } else {
            currentModel = defaultModel
        }
        options.append(
            ACPConfigOption(
                id: modelOptionID,
                name: "Model",
                description: "The model that answers this session",
                category: "model",
                currentValue: currentModel,
                options: models.map { ACPConfigSelectOption(value: $0, name: $0) }
            )
        )

        if !reasoningLevels.isEmpty {
            let currentLevel: String
            if let selectedReasoningLevel, reasoningLevels.contains(selectedReasoningLevel) {
                currentLevel = selectedReasoningLevel
            } else if selectedReasoningLevel == nil {
                // No selection: no reasoning-effort parameter is sent for
                // the session, so advertise no level rather than claiming
                // one (e.g. "none") the session is not actually using.
                currentLevel = ""
            } else {
                currentLevel = reasoningLevels.contains(reasoningNone)
                    ? reasoningNone
                    : reasoningLevels[0]
            }
            options.append(
                ACPConfigOption(
                    id: reasoningOptionID,
                    name: "Reasoning Level",
                    description: "How much extended reasoning the model applies",
                    category: "thought_level",
                    currentValue: currentLevel,
                    options: reasoningLevels.map { level in
                        ACPConfigSelectOption(
                            value: level,
                            name: level.capitalized,
                            description: level == reasoningNone
                                ? "No extended reasoning"
                                : nil
                        )
                    }
                )
            )
        }

        return options
    }

    /// Encodes options into the plain JSON objects `sendJSON` takes. An
    /// option that fails to encode is dropped (it cannot happen with the
    /// fixed shapes above, but one bad option should not sink the response).
    public static func jsonObjects(_ options: [ACPConfigOption]) -> [[String: Any]] {
        options.compactMap { option in
            guard let data = try? JSONEncoder().encode(option),
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return nil }
            return object
        }
    }
}