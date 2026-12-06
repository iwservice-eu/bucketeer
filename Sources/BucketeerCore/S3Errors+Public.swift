import Foundation

// Public constructors for `S3ServiceError`, so code that sends its own (streamed) requests —
// the transfer engine — can report server errors the same way the client does.
extension S3ServiceError {
    /// Public constructor (the memberwise initializer is internal).
    public static func make(operation: String, statusCode: Int, code: String, message: String,
                            requestID: String? = nil, rawBody: String = "") -> S3ServiceError {
        S3ServiceError(operation: operation, statusCode: statusCode, code: code, message: message,
                       requestID: requestID, rawBody: rawBody)
    }

    /// Builds the error for a failed response (parses an `<Error>` document when present).
    public static func fromResponse(operation: String, response: HTTPURLResponse, body: Data) -> S3ServiceError {
        from(operation: operation, statusCode: response.statusCode, headers: response.allHeaderFields, body: body)
    }

    /// An `<Error>` document returned with HTTP 200 (CopyObject, UploadPartCopy, CompleteMultipartUpload).
    public static func errorDocument(in body: Data, operation: String) -> S3ServiceError? {
        S3Client.errorDocument(in: body, operation: operation)
    }
}
