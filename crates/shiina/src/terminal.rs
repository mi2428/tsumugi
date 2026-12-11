//! Terminal RAII guard; restores the terminal on drop, panic, and shutdown.

use crossterm::execute;
use crossterm::terminal::{
    disable_raw_mode, enable_raw_mode, EnterAlternateScreen, LeaveAlternateScreen,
};
use ratatui::backend::CrosstermBackend;
use ratatui::Terminal;
use std::io::{self, Stdout};

pub type TuiTerminal = Terminal<CrosstermBackend<Stdout>>;

pub struct TuiGuard {
    pub terminal: TuiTerminal,
}

impl TuiGuard {
    pub fn new() -> io::Result<Self> {
        enable_raw_mode()?;
        let init_result = (|| -> io::Result<TuiTerminal> {
            execute!(
                io::stdout(),
                EnterAlternateScreen,
                crossterm::cursor::Hide,
                crossterm::event::EnableMouseCapture
            )?;
            Terminal::new(CrosstermBackend::new(io::stdout()))
        })();
        match init_result {
            Ok(terminal) => {
                install_panic_hook();
                Ok(TuiGuard { terminal })
            }
            Err(e) => {
                restore_terminal();
                Err(e)
            }
        }
    }
}

impl Drop for TuiGuard {
    fn drop(&mut self) {
        restore_terminal();
    }
}

pub fn restore_terminal() {
    let _ = disable_raw_mode();
    let _ = execute!(
        io::stdout(),
        crossterm::event::DisableMouseCapture,
        crossterm::cursor::Show,
        LeaveAlternateScreen
    );
}

pub fn install_panic_hook() {
    let default_hook = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        restore_terminal();
        default_hook(info);
    }));
}
