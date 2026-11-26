import AppIntents

enum ComplicationLayout: String, AppEnum {
    case resources, network
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "矩形内容"
    static let caseDisplayRepresentations: [ComplicationLayout: DisplayRepresentation] = [
        .resources: "CPU / 内存 / 磁盘",
        .network: "网络与三项资源"
    ]
}
