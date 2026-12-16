//! Linux desktop window for one local vault.
//!
//! The session in the library owns file safety. This file is only the window.

use cairn_linux::{
    OpenNote, Reload, SessionError, Vault, load_recent_vault, matching_notes, store_recent_vault,
};
use eframe::egui;
use std::path::PathBuf;

fn main() -> eframe::Result {
    let mut arguments = std::env::args().skip(1);
    let argument = arguments.next();
    if matches!(argument.as_deref(), Some("-h" | "--help")) {
        print_usage();
        std::process::exit(0);
    }
    if arguments.next().is_some() {
        print_usage();
        std::process::exit(2);
    }

    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_inner_size([1120.0, 760.0])
            .with_min_inner_size([720.0, 480.0])
            .with_title("Cairn Notes"),
        ..Default::default()
    };
    eframe::run_native(
        "cairn-linux",
        options,
        Box::new(move |_creation| Ok(Box::new(CairnApp::new(argument)))),
    )
}

fn print_usage() {
    eprintln!(
        "Usage: cairn-linux [VAULT]\n\n\
         Open a Markdown vault. With no path, reopen the last folder."
    );
}

fn config_home() -> PathBuf {
    std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .filter(|path| !path.as_os_str().is_empty())
        .unwrap_or_else(|| {
            std::env::var_os("HOME")
                .map(|home| PathBuf::from(home).join(".config"))
                .unwrap_or_else(|| PathBuf::from(".config"))
        })
}

fn paper(ctx: &egui::Context) {
    let mut visuals = egui::Visuals::light();
    visuals.panel_fill = egui::Color32::from_rgb(248, 244, 236);
    visuals.window_fill = visuals.panel_fill;
    visuals.extreme_bg_color = egui::Color32::from_rgb(255, 252, 247);
    visuals.faint_bg_color = egui::Color32::from_rgb(236, 230, 218);
    visuals.override_text_color = Some(egui::Color32::from_rgb(48, 42, 36));
    ctx.set_visuals(visuals);
    ctx.style_mut(|style| {
        style
            .text_styles
            .insert(egui::TextStyle::Body, egui::FontId::proportional(15.0));
        style
            .text_styles
            .insert(egui::TextStyle::Button, egui::FontId::proportional(15.0));
        style
            .text_styles
            .insert(egui::TextStyle::Monospace, egui::FontId::monospace(15.0));
    });
}

struct CairnApp {
    vault_path: String,
    new_note: String,
    filter: String,
    vault: Option<Vault>,
    paths: Vec<String>,
    warnings: Vec<String>,
    note: Option<OpenNote>,
    status: String,
    conflict: bool,
    themed: bool,
    title: String,
}

impl CairnApp {
    fn new(path: Option<String>) -> Self {
        let mut app = Self {
            vault_path: String::new(),
            new_note: String::new(),
            filter: String::new(),
            vault: None,
            paths: Vec::new(),
            warnings: Vec::new(),
            note: None,
            status: "Open a vault folder to begin.".into(),
            conflict: false,
            themed: false,
            title: String::new(),
        };
        if let Some(path) = path {
            app.vault_path = path;
            app.open_vault();
        } else if let Some(path) = load_recent_vault(&config_home()) {
            app.vault_path = path;
            app.open_vault();
        }
        app
    }

    fn dirty(&self) -> bool {
        self.note.as_ref().is_some_and(OpenNote::dirty)
    }

    fn open_vault(&mut self) {
        if self.dirty() {
            self.status = "Save or discard unsaved edits before opening another vault.".into();
            return;
        }
        let path = self.vault_path.trim();
        if path.is_empty() {
            self.status = "Enter a vault folder.".into();
            return;
        }
        match Vault::open(path) {
            Ok(vault) => match vault.list() {
                Ok(list) => {
                    self.vault_path = vault.root().display().to_string();
                    self.paths = list.paths;
                    self.warnings = list.warnings;
                    self.note = None;
                    self.conflict = false;
                    self.status = format!("{} notes", self.paths.len());
                    if let Err(error) = store_recent_vault(&config_home(), vault.root()) {
                        self.status =
                            format!("{}. Could not remember this folder: {error}", self.status);
                    }
                    self.vault = Some(vault);
                }
                Err(error) => {
                    self.fail(error);
                }
            },
            Err(error) => self.fail(error),
        }
    }

    fn fail(&mut self, error: SessionError) {
        self.status = error.to_string();
        self.vault = None;
        self.note = None;
        self.paths.clear();
        self.warnings.clear();
        self.conflict = false;
    }

    fn refresh_list(&mut self) {
        let Some(vault) = &self.vault else {
            return;
        };
        match vault.list() {
            Ok(list) => {
                self.paths = list.paths;
                self.warnings = list.warnings;
            }
            Err(error) => self.status = error.to_string(),
        }
    }

    fn open_note(&mut self, path: &str) {
        if self.note.as_ref().is_some_and(|note| note.path == path) {
            return;
        }
        if self.dirty() {
            self.status = "Save or discard unsaved edits before opening another note.".into();
            return;
        }
        let Some(vault) = &self.vault else {
            return;
        };
        match vault.read(path) {
            Ok(note) => {
                self.status = path.to_owned();
                self.conflict = false;
                self.note = Some(note);
            }
            Err(error) => self.status = error.to_string(),
        }
    }

    fn save(&mut self) {
        let Some(vault) = &self.vault else {
            return;
        };
        let Some(note) = &self.note else {
            return;
        };
        if !note.dirty() {
            self.status = "No unsaved changes.".into();
            return;
        }
        match vault.save(note) {
            Ok(saved) => {
                self.status = format!("Saved {}", saved.path);
                self.conflict = false;
                self.note = Some(saved);
            }
            Err(error) => {
                self.conflict = matches!(error, SessionError::Changed);
                self.status = error.to_string();
            }
        }
    }

    fn discard(&mut self) {
        let Some(note) = &mut self.note else {
            return;
        };
        match String::from_utf8(note.original.clone()) {
            Ok(text) => {
                note.text = text;
                self.conflict = false;
                self.status = "Discarded unsaved edits.".into();
            }
            Err(_) => self.status = "This buffer is no longer UTF-8.".into(),
        }
    }

    fn reload(&mut self) {
        let Some(vault) = &self.vault else {
            return;
        };
        let Some(note) = &self.note else {
            return;
        };
        match vault.reconcile(note) {
            Ok(Reload::Current) => self.status = "No changes on disk.".into(),
            Ok(Reload::Updated(updated)) => {
                self.status = if updated.dirty() {
                    "Merged edits from disk. Save to keep the merge.".into()
                } else {
                    "Reloaded the note from disk.".into()
                };
                self.conflict = false;
                self.note = Some(updated);
            }
            Ok(Reload::Conflict) => {
                self.conflict = true;
                self.status = "The file changed on disk and the edits overlap. Copy your text, or load the disk version.".into();
            }
            Err(error) => self.status = error.to_string(),
        }
    }

    fn load_disk(&mut self) {
        let Some(vault) = &self.vault else {
            return;
        };
        let Some(path) = self.note.as_ref().map(|note| note.path.clone()) else {
            return;
        };
        match vault.read(&path) {
            Ok(note) => {
                self.note = Some(note);
                self.conflict = false;
                self.status = "Loaded the disk version.".into();
            }
            Err(error) => self.status = error.to_string(),
        }
    }

    fn create_note(&mut self) {
        if self.vault.is_none() {
            self.status = "Open a vault first.".into();
            return;
        }
        if self.dirty() {
            self.status = "Save or discard unsaved edits before creating a note.".into();
            return;
        }
        let mut relative = self
            .new_note
            .trim()
            .trim_start_matches('/')
            .replace('\\', "/");
        if relative.is_empty() {
            self.status = "Enter a note path, such as Notes/Day.md.".into();
            return;
        }
        let file = relative.rsplit('/').next().unwrap_or(relative.as_str());
        if !file.contains('.') {
            relative.push_str(".md");
        }
        let Some(vault) = &self.vault else {
            return;
        };
        match vault.create(&relative, "") {
            Ok(note) => {
                let path = note.path.clone();
                self.note = Some(note);
                self.new_note.clear();
                self.conflict = false;
                self.status = format!("Created {path}");
                self.refresh_list();
            }
            Err(error) => self.status = error.to_string(),
        }
    }
}

impl eframe::App for CairnApp {
    fn update(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        // Setting the style every frame invalidates egui's cache and the window
        // repaints forever. Apply it once.
        if !self.themed {
            paper(ctx);
            self.themed = true;
        }
        let title = match &self.note {
            Some(note) if note.dirty() => format!("● {} — Cairn Notes", note.path),
            Some(note) => format!("{} — Cairn Notes", note.path),
            None => "Cairn Notes".into(),
        };
        if title != self.title {
            self.title.clone_from(&title);
            ctx.send_viewport_cmd(egui::ViewportCommand::Title(title));
        }
        let save_shortcut = egui::KeyboardShortcut::new(egui::Modifiers::COMMAND, egui::Key::S);
        if ctx.input_mut(|input| input.consume_shortcut(&save_shortcut)) {
            self.save();
        }

        self.toolbar(ctx);
        let chosen = self.note_list(ctx);
        self.link_list(ctx);
        self.editor(ctx);
        self.status_bar(ctx);
        if let Some(path) = chosen {
            self.open_note(&path);
        }
    }
}

impl CairnApp {
    fn toolbar(&mut self, ctx: &egui::Context) {
        egui::TopBottomPanel::top("toolbar").show(ctx, |ui| {
            ui.add_space(6.0);
            ui.horizontal(|ui| {
                ui.heading("Cairn Notes");
                ui.label("Vault");
                let path = ui.add(
                    egui::TextEdit::singleline(&mut self.vault_path)
                        .desired_width(420.0)
                        .hint_text("path/to/vault"),
                );
                if ui.button("Open").clicked()
                    || (path.lost_focus() && ui.input(|input| input.key_pressed(egui::Key::Enter)))
                {
                    self.open_vault();
                }
            });
            ui.horizontal(|ui| {
                ui.label("New note");
                let created = ui.add(
                    egui::TextEdit::singleline(&mut self.new_note)
                        .desired_width(280.0)
                        .hint_text("Notes/Day.md"),
                );
                if ui.button("Create").clicked()
                    || (created.lost_focus()
                        && ui.input(|input| input.key_pressed(egui::Key::Enter)))
                {
                    self.create_note();
                }
            });
            ui.add_space(4.0);
        });
    }

    fn note_list(&mut self, ctx: &egui::Context) -> Option<String> {
        let mut chosen = None;
        egui::SidePanel::left("notes")
            .resizable(true)
            .default_width(240.0)
            .show(ctx, |ui| {
                ui.add_space(6.0);
                ui.add(
                    egui::TextEdit::singleline(&mut self.filter)
                        .desired_width(f32::INFINITY)
                        .hint_text("Filter notes"),
                );
                ui.add_space(4.0);
                let shown = matching_notes(&self.paths, &self.filter);
                egui::ScrollArea::vertical().show(ui, |ui| {
                    if shown.is_empty() {
                        ui.label("No matching notes.");
                    }
                    for path in shown {
                        let selected = self.note.as_ref().is_some_and(|note| note.path == path);
                        if ui.selectable_label(selected, path).clicked() {
                            chosen = Some(path.to_owned());
                        }
                    }
                });
                if !self.warnings.is_empty() {
                    ui.separator();
                    ui.label(format!("{} scan warnings", self.warnings.len()));
                    for warning in self.warnings.iter().take(8) {
                        ui.label(warning);
                    }
                }
            });
        chosen
    }

    fn link_list(&mut self, ctx: &egui::Context) {
        let mut chosen = None;
        egui::SidePanel::right("links")
            .resizable(true)
            .default_width(240.0)
            .show(ctx, |ui| {
                ui.add_space(6.0);
                ui.heading("Links");
                let Some(vault) = &self.vault else {
                    ui.label("Open a note to resolve its links.");
                    return;
                };
                let Some(note) = &self.note else {
                    ui.label("Open a note to resolve its links.");
                    return;
                };
                let links = vault.links(note, &self.paths);
                if links.is_empty() {
                    ui.label("No links in this note.");
                    return;
                }
                egui::ScrollArea::vertical().show(ui, |ui| {
                    for link in links {
                        match &link.note {
                            Some(path) => {
                                if ui.add(egui::Button::new(path).truncate()).clicked() {
                                    chosen = Some(path.clone());
                                }
                            }
                            None if link.embed => {
                                ui.label(format!("{} (attachment)", link.target));
                            }
                            None => {
                                ui.label(format!("{} (unresolved)", link.target));
                            }
                        }
                    }
                });
            });
        if let Some(path) = chosen {
            self.open_note(&path);
        }
    }

    fn editor(&mut self, ctx: &egui::Context) {
        egui::CentralPanel::default().show(ctx, |ui| {
            let Some(note) = &mut self.note else {
                ui.centered_and_justified(|ui| {
                    ui.label("Choose a note, or create one.");
                });
                return;
            };
            ui.horizontal(|ui| {
                ui.monospace(&note.path);
                if note.dirty() {
                    ui.label("Unsaved");
                }
                if note.has_open_tasks() {
                    ui.label("Open tasks");
                }
            });
            ui.separator();
            let rows = (ui.available_height() / 20.0).clamp(8.0, 80.0) as usize;
            egui::ScrollArea::vertical().show(ui, |ui| {
                ui.add(
                    egui::TextEdit::multiline(&mut note.text)
                        .code_editor()
                        .desired_width(f32::INFINITY)
                        .desired_rows(rows)
                        .lock_focus(true)
                        .frame(false),
                );
            });
        });
    }

    fn status_bar(&mut self, ctx: &egui::Context) {
        egui::TopBottomPanel::bottom("status").show(ctx, |ui| {
            ui.add_space(4.0);
            ui.horizontal(|ui| {
                if ui.button("Save").clicked() {
                    self.save();
                }
                if ui
                    .add_enabled(self.dirty(), egui::Button::new("Discard"))
                    .clicked()
                {
                    self.discard();
                }
                if ui
                    .add_enabled(self.note.is_some(), egui::Button::new("Reload"))
                    .clicked()
                {
                    self.reload();
                }
                if self.conflict && ui.button("Load disk version").clicked() {
                    self.load_disk();
                }
                ui.label("Ctrl+S saves");
            });
            ui.label(&self.status);
            ui.add_space(4.0);
        });
    }
}
