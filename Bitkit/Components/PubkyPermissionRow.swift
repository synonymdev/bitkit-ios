import SwiftUI

/// One right an app asks for or has.
struct PubkyPermissionRow: View {
    let title: String
    var access: String?

    var body: some View {
        HStack(spacing: 4) {
            Image("permission-folder")
                .resizable()
                .scaledToFit()
                .frame(width: 13, height: 11)
                .frame(width: 16, height: 16)
                .foregroundColor(.white)

            BodySSBText(title)
                .lineLimit(access == nil ? nil : 1)

            Spacer()

            if let access {
                CaptionMText(access, textColor: .gray1)
            }
        }.frame(minHeight: 20)
    }
}

/// What a connected service may do.
struct PubkyServicePermissions: View {
    var body: some View {
        PubkyPermissionRow(title: t("pubky_auth__service_permission_request"))
        PubkyPermissionRow(title: t("pubky_auth__service_permission_contacts"))
        PubkyPermissionRow(title: t("pubky_auth__service_permission_received"))
    }
}
