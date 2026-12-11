import OSLog

nonisolated package enum Diagnostics {
    package static let catalog = Logger(subsystem: "me.haroldmartin.Holodeck", category: "Catalog")
    package static let selection = Logger(subsystem: "me.haroldmartin.Holodeck", category: "Selection")
}
