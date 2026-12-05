//
//  ExperimentalFeaturesView.swift
//  SideStore
//
//  Created by Magesh K on 8/2/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import SwiftUI

struct ExperimentalFeaturesView: View {
    @State private var isMinimuxerBackendHotswapEnabled: Bool = UserDefaults.standard.isMinimuxerBackendHotswapEnabled

    var body: some View {
        List {
            Section {
                if #available(iOS 26.0, *) {
                    NavigationLink(destination: WirelessPairView()) {
                        Text("Wireless Pairing")
                    }
                }

                NavigationLink(destination: CacheManagementView()) {
                    Text("Cache Management")
                }
            } header: {
                Text("STANDALONE FEATURES")
            }

            Section {
                Toggle("Enable Minimuxer Backend Hotswap", isOn: Binding(
                    get: { isMinimuxerBackendHotswapEnabled },
                    set: { newValue in
                        isMinimuxerBackendHotswapEnabled = newValue
                        UserDefaults.standard.isMinimuxerBackendHotswapEnabled = newValue
                    }
                ))
            } header: {
                Text("MINIMUXER")
            }

        }
        .listStyle(.insetGrouped)
        .navigationTitle("Experimental Features")
        #if !os(tvOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
    }
}
