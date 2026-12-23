//! What a key press means to text and widgets, once modifiers and the
//! keyboard's layout are taken into account; the client maps its keys to these.

pub const Key = enum {
    enter,
    escape,
    tab,
    backspace,
    delete,
    /// Moving the caret drops the selection.
    left,
    right,
    word_left,
    word_right,
    home,
    end,
    /// Selecting moves the caret and keeps the selection's other end.
    select_left,
    select_right,
    select_word_left,
    select_word_right,
    select_home,
    select_end,
    select_all,
    copy,
    cut,
    paste,
};
