// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

/// User-facing texts come from the package's string catalog: English (the
/// development language) on Linux and with an English preferred language,
/// German on Apple platforms with German as the preferred language.
func matchesLocalized(_ text: String?, en: String, de: String) -> Bool {
    text == en || text == de
}
