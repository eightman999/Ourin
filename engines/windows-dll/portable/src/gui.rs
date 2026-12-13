//! Explicitly approved MessageBox and TaskDialog calls. A DLL never receives a host window
//! handle. Only literal UTF-8 and the fixed Win32 choices cross the pipe.
use crate::{send, vm::Vm};
use anyhow::{ensure, Result};
use std::io::{self, Read, Write};

// This value cannot be a response length (16 MiB max) or a load status.
const PROMPT: u32 = 0xffff_ffd0;
const MAX_CAPTION: usize = 512;
const MAX_TEXT: usize = 8192;
// ODL1 dialog style for a set of fixed TASKDIALOG_COMMON_BUTTON_FLAGS.
// Distinct from the normal MessageBox styles. No guest-defined button text.
const TASK: u32 = 0x1_0000;
const TASK_IDS: [u32; 6] = [1, 6, 7, 2, 4, 8];

#[derive(Default)]
pub struct Gui {
    pub enabled: bool,
    pub presented: bool,
}

impl Gui {
    pub fn managed_prompt(&mut self, style: u32, caption: &str, text: &str) -> Result<i32> {
        ensure!(self.enabled, "managed dialog not permitted");
        ensure!(!self.presented, "dialog count limit");
        ensure!(
            !caption.contains('\0') && !text.contains('\0'),
            "invalid managed dialog text"
        );
        self.presented = true;
        let id = prompt(&mut io::stdin(), &mut io::stdout(), style, caption, text)?;
        // WinForms DialogResult uses the standard button IDs. No answer
        // (including timeout) must remain DialogResult.None.
        Ok(id as i32)
    }
}

fn buttons(kind: u32) -> &'static [u32] {
    match kind & 15 {
        0 => &[1],         // OK
        1 => &[1, 2],      // OK, Cancel
        2 => &[3, 4, 5],   // Abort, Retry, Ignore
        3 => &[6, 7, 2],   // Yes, No, Cancel
        4 => &[6, 7],      // Yes, No
        5 => &[4, 2],      // Retry, Cancel
        6 => &[2, 10, 11], // Cancel, Try Again, Continue
        _ => &[],
    }
}

fn prompt(
    input: &mut impl Read,
    output: &mut impl Write,
    style: u32,
    caption: &str,
    text: &str,
) -> Result<u64> {
    let task;
    let allowed = if style & TASK != 0 {
        task = task_buttons(style & 0x3f);
        ensure!(
            style & !(TASK | 0x73f) == 0 && (style >> 8 & 7) < task.len() as u32,
            "invalid task dialog flags"
        );
        task.as_slice()
    } else {
        let allowed = buttons(style);
        ensure!(
            !allowed.is_empty() && style & !0x37f == 0,
            "invalid dialog flags"
        );
        allowed
    };
    ensure!(
        caption.len() <= MAX_CAPTION && text.len() <= MAX_TEXT,
        "dialog size limit"
    );
    output.write_all(&PROMPT.to_le_bytes())?;
    output.write_all(&style.to_le_bytes())?;
    send(output, caption.as_bytes())?;
    send(output, text.as_bytes())?;
    output.flush()?;
    let mut result = [0; 4];
    input.read_exact(&mut result)?;
    let id = u32::from_le_bytes(result);
    // Zero means the native host could not present or cancelled on timeout.
    ensure!(
        id == 0 || allowed.contains(&id),
        "invalid native dialog choice"
    );
    Ok(u64::from(id))
}

fn task_buttons(flags: u32) -> Vec<u32> {
    TASK_IDS
        .iter()
        .enumerate()
        .filter_map(|(bit, &id)| (flags & (1 << bit) != 0).then_some(id))
        .collect()
}

struct TaskDialog {
    module: u64,
    title: u64,
    instruction: u64,
    content: u64,
    supplemental: [u64; 2],
    icon: u64,
    buttons: u32,
    default: u32,
}

impl TaskDialog {
    fn indirect(vm: &Vm, addr: u64) -> Result<Self> {
        // CommCtrl.h packs TASKDIALOGCONFIG on one-byte boundaries on both CPUs.
        let width = if vm.image.is64 { 8 } else { 4 };
        let size = 32 + 16 * width;
        ensure!(vm.word(addr)? as usize == size, "invalid task dialog size");
        let bytes = vm.read(addr, size)?;
        let mut fields = bytes[4..].iter().copied();
        let mut next = |count| {
            let mut b = [0; 8];
            for dst in b.iter_mut().take(count) {
                *dst = fields.next().expect("fixed TASKDIALOGCONFIG layout");
            }
            u64::from_le_bytes(b)
        };
        next(width); // hwndParent is not a host window.
        let module = next(width);
        let flags = next(4) as u32;
        const EXPAND_FOOTER_AREA: u32 = 0x40;
        const EXPANDED_BY_DEFAULT: u32 = 0x80;
        let allowed = 0x0100_1000 | EXPAND_FOOTER_AREA | EXPANDED_BY_DEFAULT;
        ensure!(flags & !allowed == 0, "unsupported task dialog feature");
        let buttons = next(4) as u32;
        let title = next(width);
        let icon = next(width);
        let instruction = next(width);
        let content = next(width);
        ensure!(
            next(4) == 0 && next(width) == 0,
            "unsupported custom task buttons"
        );
        let default = next(4) as u32;
        // No radio buttons, verification checkbox, interactive expander
        // labels, footer icons or callbacks. cxWidth is only a layout hint.
        let radio_count = next(4);
        let radios = next(width);
        let default_radio = next(4);
        let verification = next(width);
        let expanded = next(width);
        let expand_label = next(width);
        let collapse_label = next(width);
        let footer_icon = next(width);
        let footer = next(width);
        let callback = next(width);
        let callback_data = next(width);
        ensure!(
            radio_count == 0
                && radios == 0
                && default_radio == 0
                && verification == 0
                && expand_label == 0
                && collapse_label == 0
                && footer_icon == 0
                && callback == 0
                && callback_data == 0,
            "unsupported task dialog controls"
        );
        // Always show all plain text. TDF_EXPAND_FOOTER_AREA moves the
        // expanded information below the footer, instead of below the body.
        let supplemental = if flags & EXPAND_FOOTER_AREA != 0 {
            [footer, expanded]
        } else {
            [expanded, footer]
        };
        Ok(Self {
            module,
            title,
            instruction,
            content,
            supplemental,
            icon,
            buttons,
            default,
        })
    }

    fn show(self, vm: &mut Vm, output: &[u64]) -> Result<u64> {
        ensure!(!vm.gui.presented, "dialog count limit");
        ensure!(self.buttons & !0x3f == 0, "unsupported common task buttons");
        ensure!(
            matches!(self.icon, 0 | 0xfffc..=0xffff),
            "unsupported task dialog icon"
        );
        ensure!(
            output.iter().all(|&p| p == 0 || vm.writable(p, 4)),
            "invalid task dialog result"
        );
        let mask = self.buttons.max(1); // no explicit buttons means OK
        let choices = task_buttons(mask);
        let index = if self.default == 0 {
            0
        } else {
            choices
                .iter()
                .position(|id| *id == self.default)
                .ok_or_else(|| anyhow::anyhow!("invalid default task button"))?
        };
        let string = |p| dialog_string(vm, p, true, Some(self.module));
        let caption = string(self.title)?;
        let instruction = string(self.instruction)?;
        let content = string(self.content)?;
        let [first, second] = self.supplemental;
        let message = [instruction, content, string(first)?, string(second)?]
            .into_iter()
            .filter(|s| !s.is_empty())
            .collect::<Vec<_>>()
            .join("\n\n");
        vm.gui.presented = true;
        let style = TASK | mask | ((index as u32) << 8);
        let selected = vm.with_dialog_time(|| {
            prompt(
                &mut io::stdin(),
                &mut io::stdout(),
                style,
                &caption,
                &message,
            )
        })?;
        if selected == 0 {
            vm.last_error = 1460; // ERROR_TIMEOUT. Never manufacture a choice.
            return Ok(0x8000_4005); // E_FAIL
        }
        for (i, &pointer) in output.iter().enumerate() {
            if pointer != 0 {
                vm.write_u32(pointer, if i == 0 { selected as u32 } else { 0 })?;
            }
        }
        Ok(0) // S_OK
    }
}

fn dialog_string(vm: &Vm, ptr: u64, wide: bool, module: Option<u64>) -> Result<String> {
    if ptr == 0 {
        return Ok(String::new());
    }
    if let Ok(id) = u16::try_from(ptr) {
        return module
            .and_then(|m| crate::resources::dialog_text(vm, m, id))
            .ok_or_else(|| anyhow::anyhow!("missing dialog string resource"));
    }
    vm.string(ptr, wide)
}

fn indirect(vm: &Vm, p: u64) -> Result<(u64, u64, u64, u32)> {
    let width = if vm.image.is64 { 8 } else { 4 };
    let expected = if vm.image.is64 { 80 } else { 40 };
    ensure!(vm.word(p)? == expected, "invalid message box parameters");
    let pointer = |i| -> Result<u64> {
        let mut data = [0; 8];
        data[..width].copy_from_slice(&vm.read(p + (i * width) as u64, width)?);
        Ok(u64::from_le_bytes(data))
    };
    // Resource identifiers, owners and callback addresses never cross the pipe.
    ensure!(pointer(8usize)? == 0, "unsupported message box callback");
    Ok((
        pointer(2usize)?,
        pointer(3usize)?,
        pointer(4usize)?,
        vm.word(p + (5 * width) as u64)?,
    ))
}

pub fn common_controls(vm: &mut Vm, name: &str, a: &[u64; 12]) -> Result<Option<(u64, usize)>> {
    if !vm.gui.enabled {
        return Ok(None);
    }
    match name {
        "TaskDialog" => {
            let dialog = TaskDialog {
                module: a[1],
                title: a[2],
                instruction: a[3],
                content: a[4],
                supplemental: [0; 2],
                buttons: a[5] as u32,
                icon: a[6],
                default: 0,
            };
            Ok(Some((dialog.show(vm, &a[7..8])?, 8)))
        }
        "TaskDialogIndirect" => {
            let dialog = TaskDialog::indirect(vm, a[0])?;
            Ok(Some((dialog.show(vm, &a[1..4])?, 4)))
        }
        _ => Ok(None),
    }
}

pub fn invoke(vm: &mut Vm, name: &str, a: &[u64; 12]) -> Result<Option<(u64, usize)>> {
    if !vm.gui.enabled {
        return Ok(None);
    }
    let (module, text, caption, style, argc) = match name {
        "MessageBoxA" | "MessageBoxW" => (None, a[1], a[2], a[3] as u32, 4),
        "MessageBoxExA" | "MessageBoxExW" => (None, a[1], a[2], a[3] as u32, 5),
        "MessageBoxIndirectA" | "MessageBoxIndirectW" => {
            let (instance, body, title, flags) = indirect(vm, a[0])?;
            (Some(instance), body, title, flags, 1)
        }
        // There are no addressable windows in the isolated process.
        "GetActiveWindow" | "GetForegroundWindow" => return Ok(Some((0, 0))),
        "GetLastActivePopup" | "IsWindow" => return Ok(Some((0, 1))),
        _ => return Ok(None),
    };
    ensure!(!vm.gui.presented, "dialog count limit");
    let wide = name.ends_with('W');
    let string = |p| dialog_string(vm, p, wide, module);
    let (caption, text) = (string(caption)?, string(text)?);
    // Ignore window positioning, topmost, system-modal and foreground flags.
    // Help/callback and custom resource requests cannot be represented.
    ensure!(style & 0x4080 == 0, "unsupported dialog feature");
    vm.gui.presented = true;
    let choice = vm.with_dialog_time(|| {
        prompt(
            &mut io::stdin(),
            &mut io::stdout(),
            style & 0x37f,
            &caption,
            &text,
        )
    })?;
    if choice == 0 {
        vm.last_error = 1460; // ERROR_TIMEOUT
    }
    Ok(Some((choice, argc)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_offered_button_ids_are_accepted() {
        let mut out = Vec::new();
        for (kind, ids) in [
            (0, &[1][..]),
            (1, &[1, 2]),
            (2, &[3, 4, 5]),
            (3, &[6, 7, 2]),
            (4, &[6, 7]),
            (5, &[4, 2]),
            (6, &[2, 10, 11]),
        ] {
            for id in 0u32..=12 {
                out.clear();
                let result = prompt(
                    &mut id.to_le_bytes().as_slice(),
                    &mut out,
                    0x100 | kind,
                    "見出し",
                    "確認",
                );
                assert_eq!(result.is_ok(), id == 0 || ids.contains(&id));
                assert_eq!(&out[..4], &PROMPT.to_le_bytes());
            }
        }
    }

    #[test]
    fn task_dialog_only_accepts_the_requested_system_choices() {
        for mask in 1..=63 {
            let expected = task_buttons(mask);
            for id in 0u32..=11 {
                let style = TASK | mask | ((expected.len() as u32 - 1) << 8);
                let result = prompt(&mut &id.to_le_bytes()[..], &mut Vec::new(), style, "", "");
                assert_eq!(result.is_ok(), id == 0 || expected.contains(&id));
            }
        }
        for style in [TASK, TASK | 0x101, TASK | 0x40, TASK | 0xffff] {
            let mut out = Vec::new();
            assert!(prompt(&mut &1u32.to_le_bytes()[..], &mut out, style, "", "").is_err());
            assert!(out.is_empty());
        }
    }

    #[test]
    fn reject_invalid_dialogs_before_output() {
        for (style, title, body) in [
            (7, String::new(), String::new()),
            (0, "鈴".repeat(171), String::new()),
            (1, String::new(), "a".repeat(8193)),
        ] {
            let mut out = Vec::new();
            assert!(prompt(&mut &[][..], &mut out, style, &title, &body).is_err());
            assert!(out.is_empty());
        }
        assert!(prompt(&mut &[][..], &mut Vec::new(), 0, "", "").is_err());
    }
}
