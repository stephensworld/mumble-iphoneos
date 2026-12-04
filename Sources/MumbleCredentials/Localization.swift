// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

#if !canImport(Darwin)
// swift-corelibs-foundation has no `String(localized:bundle:)`. Outside
// Apple platforms user-facing texts stay in the development language
// (English); the string catalog in `Resources` is only used on Apple
// platforms.
extension String {
    init(localized value: String, bundle: Bundle) {
        self = value
    }
}
#endif
