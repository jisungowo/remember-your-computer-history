extension Card {
    /// Require three different task references before showing an on-demand skill.
    /// Keep the evidence even while hidden, so a later run can update it.
    var readyToSuggest: Bool {
        kind == "automation" || ids.count >= 3
    }
}
