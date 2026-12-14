pub const DOWN: u32 = 10;
const UP: u32 = 11;
const FLAGS: u32 = 12;
const SHIFT: u64 = 1 << 17;
const CTRL: u64 = 1 << 18;
const OPTION: u64 = 1 << 19;
const CMD: u64 = 1 << 20;
const MODIFIERS: u64 = CMD | CTRL | OPTION | SHIFT;
const TAB: u16 = 48;
const NONE: u16 = u16::MAX;
pub const GESTURE: u8 = 9;

#[repr(u8)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Action {
    Focus = 0,
    Close = 1,
    Minimize = 2,
    Fullscreen = 3,
    Quit = 4,
    Hide = 5,
}

pub const ACTIONS: [Action; 6] = [
    Action::Focus,
    Action::Close,
    Action::Minimize,
    Action::Fullscreen,
    Action::Quit,
    Action::Hide,
];

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Command {
    Start { profile: u8, reverse: bool },
    Step(isize),
    Row(isize),
    Act(Action),
    Select,
    Search(bool),
    Cancel,
}

#[derive(Clone, Copy)]
struct Binding {
    key: u16,
    flags: u64,
    hold: u64,
    release: u8,
}

impl Binding {
    const EMPTY: Self = Self {
        key: NONE,
        flags: 0,
        hold: 0,
        release: 0,
    };
}

// Profiles 0...8, trackpad, then the nine commands in shortcutKeys() order.
pub struct Keys {
    bindings: [Binding; 19],
    count: u8,
    arrows: bool,
    vim: bool,
    profile: Option<u8>,
    holding: bool,
    previous: bool,
    pub searching: bool,
    consumed: u128,
}

impl Default for Keys {
    fn default() -> Self {
        Self {
            bindings: [Binding::EMPTY; 19],
            count: 0,
            arrows: true,
            vim: false,
            profile: None,
            holding: false,
            previous: false,
            searching: false,
            consumed: 0,
        }
    }
}

impl Keys {
    pub fn settings(&mut self, count: u8, arrows: bool, vim: bool) {
        self.count = count.min(GESTURE);
        self.arrows = arrows;
        self.vim = vim;
    }

    pub fn bind(&mut self, slot: u8, key: u16, flags: u64, hold: u64, release: u8) {
        self.bindings[slot as usize] = Binding {
            key,
            flags: flags & MODIFIERS,
            hold: hold & MODIFIERS,
            release,
        };
    }

    pub fn active(&self) -> bool {
        self.profile.is_some()
    }
    pub fn gesture(&self) -> bool {
        self.profile == Some(GESTURE)
    }

    pub fn begin(&mut self, profile: u8, reverse: bool, holding: bool) -> Command {
        self.profile = Some(profile);
        self.holding = holding;
        self.previous = false;
        self.searching = self.bindings[profile as usize].release == 2;
        Command::Start { profile, reverse }
    }

    pub fn end(&mut self) {
        self.profile = None;
        self.searching = false;
        self.holding = false;
        self.previous = false;
    }

    pub fn release(&mut self) -> Option<Command> {
        self.holding = false;
        if !self.searching && self.bindings[self.profile? as usize].release == 0 {
            Some(Command::Act(Action::Focus))
        } else {
            None
        }
    }

    pub fn toggle(&mut self) -> Command {
        self.searching = !self.searching;
        Command::Search(self.searching)
    }

    fn escape(&mut self, release: u8) -> Command {
        if self.searching && release != 2 {
            self.toggle()
        } else {
            Command::Cancel
        }
    }

    fn trigger(&self, key: u16, mods: u64) -> Option<(u8, bool)> {
        let mut reverse = None;
        let prev = self.bindings[11];
        for i in 0..self.count {
            let b = self.bindings[i as usize];
            if b.key != key || b.key == NONE {
                continue;
            }
            let chord = b.flags | b.hold;
            if mods == chord {
                return Some((i, false));
            }
            if prev.key == NONE
                && prev.flags != 0
                && mods == chord | prev.flags
                && reverse.is_none()
            {
                reverse = Some((i, true));
            }
        }
        reverse
    }

    // The eligibility callback may ask AX about a fullscreen exception. Never
    // call it for ordinary typing or for navigation inside a running session.
    pub fn input(
        &mut self,
        ty: u32,
        key: u16,
        flags: u64,
        repeat: bool,
        allowed: impl FnOnce() -> bool,
    ) -> (bool, Option<Command>) {
        use Command::*;
        let bit = 1u128.checked_shl(key as u32).unwrap_or(0);
        if ty == UP {
            let matched = self.consumed & bit != 0;
            self.consumed &= !bit;
            return (matched, None);
        }
        let mods = flags & MODIFIERS;
        if ty == FLAGS {
            let Some(index) = self.profile else {
                return (false, None);
            };
            let b = self.bindings[index as usize];
            if self.holding && b.hold != 0 && mods & b.hold != b.hold {
                return (false, self.release());
            }
            // A modifier-only Previous fires on its own release, not also on
            // Shift-Tab. A Shift used to type in search is never navigation.
            let prev = self.bindings[11];
            let down = prev.key == NONE
                && prev.flags != 0
                && (mods == prev.flags | b.hold || (!self.searching && mods == prev.flags));
            let step = self.previous && !down && mods & prev.flags == 0;
            self.previous = down;
            return (false, step.then_some(Step(-1)));
        }
        if ty != DOWN {
            return (false, None);
        }
        self.previous = false;
        if let Some((index, reverse)) = self.trigger(key, mods) {
            if self.profile != Some(index) {
                if repeat || !allowed() {
                    return (repeat && self.consumed & bit != 0, None);
                }
                self.consumed |= bit;
                return (true, Some(self.begin(index, reverse, true)));
            }
            self.consumed |= bit;
            return (true, Some(Step(if reverse { -1 } else { 1 })));
        }
        let Some(index) = self.profile else {
            return (repeat && self.consumed & bit != 0, None);
        };
        let b = self.bindings[index as usize];
        let mut command = None;
        let printable = !matches!(key, 36 | 48 | 53 | 76 | 115..=126);
        for slot in 10..19 {
            let k = self.bindings[slot];
            if k.key != key || key == NONE {
                continue;
            }
            let bare_text = self.searching && printable && k.flags & (CMD | CTRL) == 0;
            if !(mods == k.flags && !bare_text
                || mods == k.flags | b.hold && (!bare_text || b.hold != 0))
            {
                continue;
            }
            command = Some(match slot {
                10 => Act(Action::Focus),
                11 => Step(-1),
                12 => self.escape(b.release),
                13..=17 => Act(ACTIONS[slot - 12]),
                18 => self.toggle(),
                _ => unreachable!(),
            });
            break;
        }
        if command.is_none() {
            let navigate = self.arrows || self.searching;
            command = match key {
                123 if navigate => Some(Step(-1)),
                124 if navigate => Some(Step(1)),
                125 if navigate => Some(Row(1)),
                126 if navigate => Some(Row(-1)),
                4 if self.vim && !self.searching => Some(Step(-1)),
                37 if self.vim && !self.searching => Some(Step(1)),
                38 if self.vim && !self.searching => Some(Row(1)),
                40 if self.vim && !self.searching => Some(Row(-1)),
                TAB if self.searching => return (true, None),
                36 | 76 if self.searching => Some(Act(Action::Focus)),
                53 if self.searching => Some(self.escape(b.release)),
                _ if self.searching => return (false, None),
                _ if key == b.key && (mods & !SHIFT) == (b.flags & !b.hold & !SHIFT) => {
                    Some(Step(if mods & SHIFT == 0 { 1 } else { -1 }))
                }
                49 | 76 => Some(Act(Action::Focus)),
                _ => return (false, Some(Cancel)),
            };
        }
        self.consumed |= bit;
        if repeat && matches!(command, Some(Act(_) | Search(_))) {
            if matches!(command, Some(Search(_))) {
                self.searching = !self.searching;
            }
            return (true, None);
        }
        (true, command)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use Command::*;
    fn keys() -> Keys {
        let mut k = Keys::default();
        k.settings(9, true, false);
        k.bind(0, TAB, 0, CMD, 0);
        k.bind(1, 50, 0, OPTION, 0);
        k.bind(8, 18, SHIFT, CTRL | OPTION, 2);
        for (i, key) in [36, NONE, 53, 13, 46, 3, 12, 4, 1].into_iter().enumerate() {
            k.bind((10 + i) as u8, key, if i == 1 { SHIFT } else { 0 }, 0, 0);
        }
        k
    }
    #[test]
    fn modifiers_release_and_paired_key_up() {
        let mut k = keys();
        assert_eq!(
            k.input(DOWN, TAB, CMD | CTRL, false, || panic!()),
            (false, None)
        );
        assert_eq!(
            k.input(DOWN, TAB, CMD | SHIFT, false, || true).1,
            Some(Start {
                profile: 0,
                reverse: true
            })
        );
        assert_eq!(k.input(FLAGS, 56, CMD, false, || false).1, None);
        assert_eq!(k.input(DOWN, TAB, CMD, true, || false).1, Some(Step(1)));
        assert_eq!(
            k.input(FLAGS, 55, 0, false, || false),
            (false, Some(Act(Action::Focus)))
        );
        k.end();
        assert_eq!(k.input(UP, TAB, 0, false, || false), (true, None));
        assert_eq!(k.input(DOWN, TAB, 0, false, || false), (false, None));
    }
    #[test]
    fn local_switch_cancel_and_action_repeat() {
        let mut k = keys();
        assert_eq!(
            k.input(DOWN, 50, OPTION, false, || true).1,
            Some(Start {
                profile: 1,
                reverse: false
            })
        );
        assert_eq!(
            k.input(DOWN, 12, OPTION, false, || false).1,
            Some(Act(Action::Quit))
        );
        assert_eq!(k.input(DOWN, 12, OPTION, true, || false), (true, None));
        assert_eq!(k.input(DOWN, 53, OPTION, false, || false).1, Some(Cancel));
        k.end();
        assert_eq!(k.input(FLAGS, 58, 0, false, || false), (false, None));
        assert_eq!(k.input(DOWN, 13, CMD, false, || false), (false, None));
    }
    #[test]
    fn ninth_profile_search_release_does_not_close_windows_while_typing() {
        let mut k = keys();
        assert_eq!(
            k.input(DOWN, 18, SHIFT | CTRL | OPTION, false, || true).1,
            Some(Start {
                profile: 8,
                reverse: false
            })
        );
        assert!(k.searching);
        assert_eq!(k.input(FLAGS, 58, CTRL, false, || false).1, None);
        for key in [12, 13, 4, 1, 3, 46, 49] {
            assert_eq!(k.input(DOWN, key, 0, false, || false), (false, None));
        }
        assert_eq!(k.input(DOWN, 53, 0, false, || false).1, Some(Cancel));
    }
    #[test]
    fn normal_search_can_escape_back_into_switcher_and_stay_open() {
        let mut k = keys();
        k.begin(0, false, true);
        assert_eq!(k.input(DOWN, 1, CMD, false, || false).1, Some(Search(true)));
        assert_eq!(k.input(FLAGS, 55, 0, false, || false).1, None);
        assert_eq!(k.input(DOWN, 53, 0, false, || false).1, Some(Search(false)));
        assert_eq!(k.input(DOWN, TAB, 0, false, || false).1, Some(Step(1)));
        assert_eq!(k.input(DOWN, 53, 0, false, || false).1, Some(Cancel));
    }
    #[test]
    fn eligibility_and_hold_style() {
        let mut k = keys();
        k.bind(0, TAB, 0, CMD, 1);
        assert_eq!(k.input(DOWN, TAB, CMD, false, || false), (false, None));
        assert_eq!(k.input(UP, TAB, CMD, false, || false), (false, None));
        k.input(DOWN, TAB, CMD, false, || true);
        assert_eq!(k.input(FLAGS, 55, 0, false, || false).1, None);
        assert_eq!(
            k.input(DOWN, 36, 0, false, || false).1,
            Some(Act(Action::Focus))
        );
    }
}
