use std::{
    fs,
    path::{Path, PathBuf},
};

use rbx_dom_weak::types::{Ref, Variant};
use serde::{Deserialize, Serialize};

use crate::{
    session_id::SessionId,
    snapshot::{InstigatingSource, RojoTree},
};

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PortRequest {
    pub session_id: SessionId,
    pub entries: Vec<PortEntry>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PortEntry {
    pub path: Vec<String>,
    #[serde(default)]
    pub class_name: Option<String>,
    #[serde(default)]
    pub source: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub enum PortKind {
    Edited,
    Added,
    Removed,
    Unchanged,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PortResult {
    pub path: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub kind: Option<PortKind>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub file: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub previous: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PortResponse {
    pub results: Vec<PortResult>,
    pub settled: bool,
}

pub enum Expectation {
    Source(Vec<String>, String),
    Gone(Vec<String>),
}

pub struct Planned {
    pub result: PortResult,
    pub write: Option<(PathBuf, Option<String>)>,
    pub expectation: Option<Expectation>,
}

const RESERVED_SUFFIXES: &[&str] = &[
    ".server", ".client", ".model", ".meta", ".project", ".plugin", ".legacy", ".local",
];

pub fn find(tree: &RojoTree, path: &[String]) -> Option<Ref> {
    let mut current = tree.get_root_id();
    for name in path {
        let instance = tree.get_instance(current)?;
        current = instance.children().iter().copied().find(|child| {
            tree.get_instance(*child)
                .map(|child| child.name() == name)
                .unwrap_or(false)
        })?;
    }
    Some(current)
}

fn is_script(class_name: &str) -> bool {
    matches!(class_name, "Script" | "LocalScript" | "ModuleScript")
}

fn is_script_file(path: &Path) -> bool {
    matches!(
        path.extension().and_then(|extension| extension.to_str()),
        Some("luau") | Some("lua")
    )
}

fn script_file(tree: &RojoTree, id: Ref) -> Result<PathBuf, String> {
    let instance = tree.get_instance(id).ok_or("it is not in the project")?;
    let metadata = instance.metadata();
    match &metadata.instigating_source {
        Some(InstigatingSource::Path(path)) if path.is_dir() => metadata
            .relevant_paths
            .iter()
            .find(|candidate| {
                candidate.is_file()
                    && candidate
                        .file_name()
                        .map(|name| name.to_string_lossy().starts_with("init."))
                        .unwrap_or(false)
                    && is_script_file(candidate)
            })
            .cloned()
            .ok_or_else(|| format!("its folder {} has no init script", path.display())),
        Some(InstigatingSource::Path(path)) if is_script_file(path) => Ok(path.clone()),
        Some(InstigatingSource::Path(path)) => Err(format!(
            "its file {} is not a .luau or .lua script file",
            path.display()
        )),
        Some(InstigatingSource::ProjectNode { .. }) => {
            Err("it is defined in the project file, not in a script file".to_owned())
        }
        None => Err("Rojo does not know which file it came from".to_owned()),
    }
}

fn folder_of(tree: &RojoTree, id: Ref) -> Result<PathBuf, String> {
    let instance = tree
        .get_instance(id)
        .ok_or("its parent is not in the project")?;
    let metadata = instance.metadata();
    if let Some(InstigatingSource::Path(path)) = &metadata.instigating_source {
        if path.is_dir() {
            return Ok(path.clone());
        }
        return Err(format!(
            "its parent {} is the single file {}, not a folder; put the new script next to it instead",
            instance.name(),
            path.display()
        ));
    }
    metadata
        .relevant_paths
        .iter()
        .find(|candidate| candidate.is_dir())
        .cloned()
        .ok_or_else(|| {
            format!(
                "its parent {} is not backed by a folder on disk",
                instance.name()
            )
        })
}

fn extension_for(class_name: &str) -> Result<&'static str, String> {
    match class_name {
        "ModuleScript" => Ok(".luau"),
        "Script" => Ok(".server.luau"),
        "LocalScript" => Ok(".client.luau"),
        other => Err(format!("{} is not a script class", other)),
    }
}

fn check_name(name: &str) -> Result<(), String> {
    if name.is_empty()
        || name.contains(['/', '\\', ':', '*', '?', '"', '<', '>', '|'])
        || name.starts_with('.')
        || name == "init"
        || RESERVED_SUFFIXES
            .iter()
            .any(|suffix| name.ends_with(suffix))
    {
        return Err(format!("the name {:?} cannot be a file name", name));
    }
    Ok(())
}

fn inside(root: &Path, path: &Path) -> bool {
    path.starts_with(root)
}

fn current_source(tree: &RojoTree, id: Ref) -> Option<String> {
    match tree.get_instance(id)?.properties().get(&"Source".into()) {
        Some(Variant::String(source)) => Some(source.clone()),
        _ => None,
    }
}

fn fail(path: &[String], error: String) -> Planned {
    Planned {
        result: PortResult {
            path: path.to_vec(),
            kind: None,
            file: None,
            previous: None,
            error: Some(error),
        },
        write: None,
        expectation: None,
    }
}

pub fn plan(tree: &RojoTree, root_dir: &Path, entry: &PortEntry) -> Planned {
    let path = &entry.path;
    if path.is_empty() {
        return fail(path, "the path is empty".to_owned());
    }
    let existing = find(tree, path);

    let Some(source) = &entry.source else {
        let Some(id) = existing else {
            return Planned {
                result: PortResult {
                    path: path.clone(),
                    kind: Some(PortKind::Unchanged),
                    file: None,
                    previous: None,
                    error: None,
                },
                write: None,
                expectation: None,
            };
        };
        let file = match script_file(tree, id) {
            Ok(file) => file,
            Err(err) => return fail(path, format!("cannot delete it: {}", err)),
        };
        if file
            .file_name()
            .map(|name| name.to_string_lossy().starts_with("init."))
            .unwrap_or(false)
        {
            return fail(
                path,
                "cannot delete it: it is a folder with an init script; delete it on disk"
                    .to_owned(),
            );
        }
        if !inside(root_dir, &file) {
            return fail(
                path,
                "cannot delete it: its file is outside the project".to_owned(),
            );
        }
        return Planned {
            result: PortResult {
                path: path.clone(),
                kind: Some(PortKind::Removed),
                file: Some(file.display().to_string()),
                previous: fs::read_to_string(&file).ok(),
                error: None,
            },
            write: Some((file, None)),
            expectation: Some(Expectation::Gone(path.clone())),
        };
    };

    if let Some(id) = existing {
        let class_name = tree
            .get_instance(id)
            .map(|instance| instance.class_name().to_string())
            .unwrap_or_default();
        if !is_script(&class_name) {
            return fail(
                path,
                format!("on disk it is a {}, not a script", class_name),
            );
        }
        if let Some(wanted) = &entry.class_name {
            if wanted != &class_name {
                return fail(
                    path,
                    format!(
                        "it is a {} in Studio but a {} on disk; change the class on disk",
                        wanted, class_name
                    ),
                );
            }
        }
        let file = match script_file(tree, id) {
            Ok(file) => file,
            Err(err) => return fail(path, format!("cannot write it: {}", err)),
        };
        if !inside(root_dir, &file) {
            return fail(
                path,
                "cannot write it: its file is outside the project".to_owned(),
            );
        }
        if current_source(tree, id).as_deref() == Some(source.as_str()) {
            return Planned {
                result: PortResult {
                    path: path.clone(),
                    kind: Some(PortKind::Unchanged),
                    file: Some(file.display().to_string()),
                    previous: None,
                    error: None,
                },
                write: None,
                expectation: None,
            };
        }
        return Planned {
            result: PortResult {
                path: path.clone(),
                kind: Some(PortKind::Edited),
                file: Some(file.display().to_string()),
                previous: fs::read_to_string(&file).ok(),
                error: None,
            },
            write: Some((file, Some(source.clone()))),
            expectation: Some(Expectation::Source(path.clone(), source.clone())),
        };
    }

    let name = &path[path.len() - 1];
    if let Err(err) = check_name(name) {
        return fail(path, format!("cannot add it: {}", err));
    }
    let class_name = entry.class_name.as_deref().unwrap_or("ModuleScript");
    let extension = match extension_for(class_name) {
        Ok(extension) => extension,
        Err(err) => return fail(path, format!("cannot add it: {}", err)),
    };
    let Some(parent) = find(tree, &path[..path.len() - 1]) else {
        return fail(
            path,
            "cannot add it: its parent is not on disk either; list the parent folder's scripts after creating it on disk"
                .to_owned(),
        );
    };
    let folder = match folder_of(tree, parent) {
        Ok(folder) => folder,
        Err(err) => return fail(path, format!("cannot add it: {}", err)),
    };
    let file = folder.join(format!("{}{}", name, extension));
    if !inside(root_dir, &file) {
        return fail(
            path,
            "cannot add it: its folder is outside the project".to_owned(),
        );
    }
    if file.exists() {
        return fail(
            path,
            format!("cannot add it: {} already exists", file.display()),
        );
    }
    Planned {
        result: PortResult {
            path: path.clone(),
            kind: Some(PortKind::Added),
            file: Some(file.display().to_string()),
            previous: None,
            error: None,
        },
        write: Some((file, Some(source.clone()))),
        expectation: Some(Expectation::Source(path.clone(), source.clone())),
    }
}

pub fn apply(planned: &mut Planned) {
    let Some((file, contents)) = &planned.write else {
        return;
    };
    let outcome = match contents {
        Some(contents) => fs::write(file, contents),
        None => fs::remove_file(file),
    };
    if let Err(err) = outcome {
        planned.result.error = Some(format!("could not write {}: {}", file.display(), err));
        planned.result.kind = None;
        planned.expectation = None;
    }
}

pub fn met(tree: &RojoTree, expectation: &Expectation) -> bool {
    match expectation {
        Expectation::Source(path, source) => find(tree, path)
            .and_then(|id| current_source(tree, id))
            .map(|current| &current == source)
            .unwrap_or(false),
        Expectation::Gone(path) => find(tree, path).is_none(),
    }
}

#[cfg(test)]
mod test {
    use super::*;

    use memofs::{StdBackend, Vfs};

    use crate::serve_session::ServeSession;

    const PROJECT_FILE: &str = r#"{ "name": "port", "tree": { "$path": "src" } }"#;

    fn serve(files: &[(&str, &str)]) -> (tempfile::TempDir, ServeSession) {
        let dir = tempfile::tempdir().unwrap();
        let root = fs::canonicalize(dir.path()).unwrap();

        fs::create_dir(root.join("src")).unwrap();
        fs::write(root.join("default.project.json"), PROJECT_FILE).unwrap();
        for (name, contents) in files {
            fs::write(root.join("src").join(name), contents).unwrap();
        }

        let vfs = Vfs::new(StdBackend::new().unwrap());
        let session = ServeSession::new(vfs, &root).unwrap();

        (dir, session)
    }

    fn entry(name: &str, source: Option<&str>) -> PortEntry {
        PortEntry {
            path: vec![name.to_owned()],
            class_name: None,
            source: source.map(str::to_owned),
        }
    }

    fn plan_entry(session: &ServeSession, entry: &PortEntry) -> Planned {
        let tree = session.tree();

        plan(&tree, session.root_dir(), entry)
    }

    #[test]
    fn edit_plans_a_write_to_a_script_file() {
        let (_dir, session) = serve(&[("Module.luau", "return 1")]);

        let planned = plan_entry(&session, &entry("Module", Some("return 2")));

        assert_eq!(planned.result.kind, Some(PortKind::Edited));
        let (file, contents) = planned.write.unwrap();
        assert!(file.ends_with("src/Module.luau"));
        assert_eq!(contents.as_deref(), Some("return 2"));
    }

    #[test]
    fn delete_plans_the_removal_of_a_script_file() {
        let (_dir, session) = serve(&[("Module.luau", "return 1")]);

        let planned = plan_entry(&session, &entry("Module", None));

        assert_eq!(planned.result.kind, Some(PortKind::Removed));
        let (file, contents) = planned.write.unwrap();
        assert!(file.ends_with("src/Module.luau"));
        assert_eq!(contents, None);
    }

    #[test]
    fn edit_refuses_a_module_backed_by_a_data_file() {
        let (_dir, session) = serve(&[("Settings.json", r#"{ "volume": 1 }"#)]);

        let planned = plan_entry(&session, &entry("Settings", Some("return {}")));

        assert!(planned.write.is_none());
        assert_eq!(planned.result.kind, None);
        let error = planned.result.error.unwrap();
        assert!(error.contains("Settings.json"), "{}", error);
        assert!(
            error.contains("not a .luau or .lua script file"),
            "{}",
            error
        );
    }

    #[test]
    fn delete_refuses_a_file_that_is_not_a_script() {
        let (_dir, session) = serve(&[("Note.txt", "keep me")]);

        let planned = plan_entry(&session, &entry("Note", None));

        assert!(planned.write.is_none());
        assert_eq!(planned.result.kind, None);
        let error = planned.result.error.unwrap();
        assert!(error.contains("Note.txt"), "{}", error);
        assert!(
            error.contains("not a .luau or .lua script file"),
            "{}",
            error
        );
    }
}
