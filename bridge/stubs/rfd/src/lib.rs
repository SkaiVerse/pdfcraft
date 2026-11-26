//! Minimal stub of `rfd` 0.17 for the isolated iOS bridge build.
//! Native file & alert sheets are handled in Swift via `IosFiles`; `rfd` is never invoked at runtime on iOS.

use std::future::Future;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::task::{Context, Poll};

use raw_window_handle::{HasDisplayHandle, HasWindowHandle};

pub struct Ready<T>(Option<T>);

impl<T: Unpin> Future for Ready<T> {
    type Output = T;
    fn poll(mut self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<Self::Output> {
        match self.0.take() {
            Some(v) => Poll::Ready(v),
            None => Poll::Pending,
        }
    }
}

#[derive(Clone, Debug)]
pub struct FileHandle(PathBuf);

impl FileHandle {
    pub fn path(&self) -> &Path {
        &self.0
    }

    pub fn file_name(&self) -> String {
        self.0
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or_default()
            .to_string()
    }

    pub async fn read(&self) -> Vec<u8> {
        Vec::new()
    }

    pub async fn write(&self, _data: &[u8]) -> std::io::Result<()> {
        Err(std::io::Error::new(std::io::ErrorKind::Unsupported, "rfd stub"))
    }
}

#[derive(Clone, Debug, Default)]
pub struct AsyncFileDialog;

impl AsyncFileDialog {
    pub fn new() -> Self {
        Self
    }

    pub fn set_title(self, _title: impl Into<String>) -> Self {
        self
    }

    pub fn add_filter(self, _name: impl Into<String>, _extensions: &[impl AsRef<str>]) -> Self {
        self
    }

    pub fn set_directory<P: AsRef<Path>>(self, _path: P) -> Self {
        self
    }

    pub fn set_file_name(self, _file_name: impl Into<String>) -> Self {
        self
    }

    pub fn set_parent<W: HasWindowHandle + HasDisplayHandle>(self, _parent: &W) -> Self {
        self
    }

    pub fn pick_file(self) -> Ready<Option<FileHandle>> {
        Ready(None)
    }

    pub fn pick_files(self) -> Ready<Option<Vec<FileHandle>>> {
        Ready(None)
    }

    pub fn pick_folder(self) -> Ready<Option<FileHandle>> {
        Ready(None)
    }

    pub fn save_file(self) -> Ready<Option<FileHandle>> {
        Ready(None)
    }
}

#[derive(Clone, Debug, Default)]
pub struct FileDialog;

impl FileDialog {
    pub fn new() -> Self {
        Self
    }

    pub fn set_title(self, _title: impl Into<String>) -> Self {
        self
    }

    pub fn add_filter(self, _name: impl Into<String>, _extensions: &[impl AsRef<str>]) -> Self {
        self
    }

    pub fn set_directory<P: AsRef<Path>>(self, _path: P) -> Self {
        self
    }

    pub fn set_file_name(self, _file_name: impl Into<String>) -> Self {
        self
    }

    pub fn set_parent<W: HasWindowHandle + HasDisplayHandle>(self, _parent: &W) -> Self {
        self
    }

    pub fn pick_file(self) -> Option<PathBuf> {
        None
    }

    pub fn pick_files(self) -> Option<Vec<PathBuf>> {
        None
    }

    pub fn pick_folder(self) -> Option<PathBuf> {
        None
    }

    pub fn save_file(self) -> Option<PathBuf> {
        None
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum MessageLevel {
    #[default]
    Info,
    Warning,
    Error,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum MessageButtons {
    #[default]
    Ok,
    OkCancel,
    YesNo,
    YesNoCancel,
    OkCustom(String),
    OkCancelCustom(String, String),
    YesNoCancelCustom(String, String, String),
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum MessageDialogResult {
    Yes,
    No,
    #[default]
    Ok,
    Cancel,
    Custom(String),
}

#[derive(Clone, Debug, Default)]
pub struct AsyncMessageDialog;

impl AsyncMessageDialog {
    pub fn new() -> Self {
        Self
    }

    pub fn set_level(self, _level: MessageLevel) -> Self {
        self
    }

    pub fn set_title(self, _title: impl Into<String>) -> Self {
        self
    }

    pub fn set_description(self, _text: impl Into<String>) -> Self {
        self
    }

    pub fn set_buttons(self, _buttons: MessageButtons) -> Self {
        self
    }

    pub fn set_parent<W: HasWindowHandle + HasDisplayHandle>(self, _parent: &W) -> Self {
        self
    }

    pub fn show(self) -> Ready<MessageDialogResult> {
        Ready(Some(MessageDialogResult::Cancel))
    }
}

#[derive(Clone, Debug, Default)]
pub struct MessageDialog;

impl MessageDialog {
    pub fn new() -> Self {
        Self
    }

    pub fn set_level(self, _level: MessageLevel) -> Self {
        self
    }

    pub fn set_title(self, _title: impl Into<String>) -> Self {
        self
    }

    pub fn set_description(self, _text: impl Into<String>) -> Self {
        self
    }

    pub fn set_buttons(self, _buttons: MessageButtons) -> Self {
        self
    }

    pub fn set_parent<W: HasWindowHandle + HasDisplayHandle>(self, _parent: &W) -> Self {
        self
    }

    pub fn show(self) -> MessageDialogResult {
        MessageDialogResult::Cancel
    }
}
