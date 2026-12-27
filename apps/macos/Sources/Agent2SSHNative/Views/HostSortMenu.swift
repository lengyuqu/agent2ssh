import SwiftUI

struct HostSortMenu: View {
    @Binding var order: HostSortOrder
    let identifier: String
    var showsConnectionStatus = true

    var body: some View {
        Menu {
            ForEach(HostSortOrder.allCases.filter { showsConnectionStatus || !$0.isStatus }) { option in
                Button {
                    order = option
                } label: {
                    if option == order {
                        Label(option.title, systemImage: "checkmark")
                    } else {
                        Text(option.title)
                    }
                }
                .accessibilityIdentifier("\(identifier)-\(option.rawValue)")
            }
        } label: {
            Image(systemName: order == .defaultOrder ? "arrow.up.arrow.down" : "arrow.up.arrow.down.circle.fill")
        }
        .menuIndicator(.hidden)
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(L("主机排序"))
        .accessibilityLabel(L("主机排序"))
        .accessibilityValue(order.title)
        .accessibilityIdentifier("\(identifier)-menu")
    }
}
