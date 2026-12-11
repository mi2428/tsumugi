use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyAction {
    Quit,
    ForceQuit,
    Esc,
    Help,
    Diagnostics,
    Assets,
    Sources,
    FollowToggle,
    FollowToggleAlt,
    TranscriptFilter,
    ScrollUp,
    ScrollDown,
    PageUp,
    PageDown,
    Top,
    Bottom,
    Start,
    Stop,
    Export,
    ModalNext,
    ModalPrev,
    Confirm,
    Noop,
}

pub fn map(key: KeyEvent) -> KeyAction {
    if key.modifiers.contains(KeyModifiers::CONTROL) {
        return match key.code {
            KeyCode::Char('c') => KeyAction::ForceQuit,
            _ => KeyAction::Noop,
        };
    }
    match key.code {
        KeyCode::Char('q') => KeyAction::Quit,
        KeyCode::Esc => KeyAction::Esc,
        KeyCode::Char('?') => KeyAction::Help,
        KeyCode::Char('d') => KeyAction::Diagnostics,
        KeyCode::Char('a') => KeyAction::Assets,
        KeyCode::Char('c') => KeyAction::Sources,
        KeyCode::Char('f') | KeyCode::Char(' ') => KeyAction::FollowToggle,
        KeyCode::Char('t') => KeyAction::TranscriptFilter,
        KeyCode::Char('s') => KeyAction::Start,
        KeyCode::Char('x') => KeyAction::Stop,
        KeyCode::Char('e') => KeyAction::Export,
        KeyCode::Up | KeyCode::Char('k') => KeyAction::ScrollUp,
        KeyCode::Down | KeyCode::Char('j') => KeyAction::ScrollDown,
        KeyCode::PageUp => KeyAction::PageUp,
        KeyCode::PageDown => KeyAction::PageDown,
        KeyCode::Home => KeyAction::Top,
        KeyCode::End => KeyAction::Bottom,
        KeyCode::Tab => KeyAction::ModalNext,
        KeyCode::BackTab => KeyAction::ModalPrev,
        KeyCode::Enter => KeyAction::Confirm,
        _ => KeyAction::Noop,
    }
}
