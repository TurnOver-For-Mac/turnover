// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// What Return did in a multi-line text field, once the caret has been seen to move (4 Dec 2026).
///
/// The rule used to look only at the length: shorter text meant the text was sent (Claude's prompt, a chat box) and
/// anything else was a new line. That called two things a send that are not. Return typed over a selection: the
/// selection goes and one line break comes, so the text is shorter. And Mail's message body on 3 Dec 2026 at 17:15,
/// where the length read shorter 67 ms after the key although a line had been made.
///
/// A send clears the field, so it leaves the text shorter and the caret where it was or before it. A caret that has
/// gone on past where it was is a line made, whatever the length says. Where the caret's place cannot be read (it
/// reads 0 before and after), the length alone decides, as it did before.
///
/// Known limit, as before: a field that shows placeholder text after sending is no shorter, so it still reads as a
/// line. The log line in EditableText.newLineScript gives the numbers, to tell a real case apart when one is found.
public enum ReturnOutcome: Equatable {
    case newLine, sentText

    /// - lengthBefore, lengthAfter: the length of the field's text before the key, and once the caret has moved. An
    ///   empty field (0 before) is never a send: there was nothing to send.
    /// - caretBefore: where the caret was, or the start of the selection Return replaced. caretAfter: where it is now.
    public static func decide(lengthBefore: Int, lengthAfter: Int, caretBefore: Int, caretAfter: Int) -> ReturnOutcome {
        if lengthBefore > 0, lengthAfter < lengthBefore, caretAfter <= caretBefore { return .sentText }
        return .newLine
    }
}
