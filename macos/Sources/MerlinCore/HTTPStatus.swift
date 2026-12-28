/// The HTTP status codes the app acts on.
enum HTTPStatus {
  static let ok = 200
  static let unauthorized = 401
  static let forbidden = 403
  static let notFound = 404
  static let conflict = 409

  private static let successClass = 2
  private static let clientErrorClass = 4
  private static let serverErrorClass = 5

  static func isSuccess(_ status: Int) -> Bool { status / 100 == successClass }
  static func isClientError(_ status: Int) -> Bool { status / 100 == clientErrorClass }
  static func isServerError(_ status: Int) -> Bool { status / 100 == serverErrorClass }
}
