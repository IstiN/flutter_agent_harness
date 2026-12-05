/// gh-2618: eager keeps the byte-identical historical behaviour (pull
/// downloads every changed remote file); lazy records placeholders and
/// downloads only through `DriveSyncEngine.hydrate`.
///
/// Lives in its own leaf library so the product-profile parser
/// (`FaDriveSyncConfig`) can reference it without importing the drive
/// contract (which imports the product config for `CloudIdentity`).
enum DriveSyncMode { eager, lazy }
