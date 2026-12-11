// SPDX-License-Identifier: GPL-3.0-or-later
// What kind of field an element on a page is, for what the reading says about it.
import TurnOverAX
import ApplicationServices

/// How an element on a page is spoken as the reading moves through it, after NVDA's presentation categories
/// (source/textInfos/__init__.py, getPresentationCategory, and speech.getControlFieldSpeech; read 8 Dec 2026). One
/// category per role, so a rule for when to say an element holds for every role in its category.
public enum PresentationCategory: Equatable {
    /// Said on entering, and again on every line read inside it: a heading, a link, a control.
    case singleLine
    /// Said on entering: a list, a table, a block quote, a landmark.
    case container
    /// Said on entering, with its place: a table cell.
    case cell
    /// Not said: a group with nothing to tell.
    case layout

    public static func of(_ el: AXUIElement) -> PresentationCategory {
        of(role: el.role, subrole: el.string(kAXSubroleAttribute) ?? "")
    }

    /// Pure, so the tests can see it.
    public static func of(role: String, subrole: String) -> PresentationCategory {
        if singleLineRoles.contains(role) { return .singleLine }
        if containerRoles.contains(role) { return .container }
        if role == "AXGroup", subrole.hasPrefix("AXLandmark") || containerSubroles.contains(subrole) { return .container }
        if role == "AXCell" { return .cell }
        return .layout
    }

    static let singleLineRoles: Set<String> = [
        "AXHeading", "AXLink", "AXButton", "AXPopUpButton", "AXComboBox", "AXTextField", "AXTextArea", "AXCheckBox", "AXRadioButton",
        "AXMenuItem", "AXSlider", "AXMenuButton", "AXIncrementor", "AXDisclosureTriangle", "AXColorWell", "AXDateField", "AXTimeField",
        "AXImage",
    ]
    static let containerRoles: Set<String> = ["AXList", "AXTable", "AXMenuBar", "AXToolbar"]
    static let containerSubroles: Set<String> = ["AXBlockQuote", "AXDocumentArticle", "AXApplicationDialog", "AXApplicationAlertDialog", "AXApplicationAlert"]
}
