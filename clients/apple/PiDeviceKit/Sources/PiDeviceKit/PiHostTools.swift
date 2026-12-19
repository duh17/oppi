import Foundation

/// Tools the host app implements in Swift and offers the session as ordinary tools (`js/host-tools.ts`): the model
/// and code mode scripts call them, and a call cut off by a restart is not run again. The package knows nothing of
/// what they do; the app owns their definitions, their execution and any approval they need.
public struct PiHostTools: Sendable {
    public struct Tool: Sendable, Equatable {
        public var name: String
        public var description: String
        /// JSON Schema of the arguments, as JSON text.
        public var inputSchemaJSON: String
        /// JSON Schema of the result's structured value, as JSON text. With one, a script's `await tools.<name>()`
        /// resolves to that value (also on an error result that carries one); without, to the text.
        public var outputSchemaJSON: String?

        public init(name: String, description: String, inputSchemaJSON: String, outputSchemaJSON: String? = nil) {
            self.name = name
            self.description = description
            self.inputSchemaJSON = inputSchemaJSON
            self.outputSchemaJSON = outputSchemaJSON
        }
    }

    /// What one call returns: text for the model, and the structured value as JSON text when the tool declares an
    /// output schema.
    public struct Result: Sendable, Equatable {
        public var text: String
        public var structuredJSON: String?
        public var isError: Bool

        public init(text: String, structuredJSON: String? = nil, isError: Bool = false) {
            self.text = text
            self.structuredJSON = structuredJSON
            self.isError = isError
        }
    }

    /// Who calls, as the session knows it when the call runs.
    public struct Caller: Sendable, Equatable, Decodable {
        public struct Model: Sendable, Equatable, Decodable {
            public var provider: String
            public var id: String

            public init(provider: String, id: String) {
                self.provider = provider
                self.id = id
            }
        }

        /// The conversation's model for this call.
        public var model: Model?

        public init(model: Model? = nil) {
            self.model = model
        }
    }

    /// Runs one call. Cancellation (the turn was stopped, the runtime torn down) cancels the calling task; the
    /// handler answers what it can, and the answer of a cancelled call reaches nobody.
    public typealias Handler = @Sendable (_ name: String, _ argumentsJSON: String, _ caller: Caller) async -> Result

    public var tools: [Tool]
    public var handler: Handler

    public init(tools: [Tool], handler: @escaping Handler) {
        self.tools = tools
        self.handler = handler
    }
}
