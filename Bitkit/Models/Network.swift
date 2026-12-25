/// The bitcoin network the app runs on. The case names are part of saved keys and backups, so they must not change.
enum Network {
    case bitcoin
    case testnet
    case signet
    case regtest
}
