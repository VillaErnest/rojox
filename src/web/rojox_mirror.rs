use std::{
    collections::HashMap,
    fs,
    io::BufWriter,
    path::{Path, PathBuf},
};

use rbx_dom_weak::{
    types::{Ref, Variant},
    InstanceBuilder, WeakDom,
};
use serde::{Deserialize, Serialize};

use crate::{rojox::MirrorConfig, session_id::SessionId};

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MirrorRequest {
    pub session_id: SessionId,
    pub root: String,
    pub child: String,
    #[serde(default)]
    pub tree: Option<MirrorInstance>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MirrorInstance {
    pub id: Ref,
    pub class_name: String,
    pub name: String,
    #[serde(default)]
    pub properties: HashMap<String, Variant>,
    #[serde(default)]
    pub children: Vec<MirrorInstance>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MirrorResponse {
    pub path: String,
    pub removed: bool,
}

fn safe_file_name(name: &str) -> String {
    let cleaned: String = name
        .chars()
        .map(|c| {
            if c.is_alphanumeric() || c == ' ' || c == '-' || c == '_' || c == '(' || c == ')' {
                c
            } else {
                '_'
            }
        })
        .collect();
    let trimmed = cleaned.trim().trim_matches('.').to_owned();
    if trimmed.is_empty() {
        "_".to_owned()
    } else {
        trimmed
    }
}

pub fn target_path(
    project_dir: &Path,
    config: &MirrorConfig,
    root: &str,
    child: &str,
) -> Option<PathBuf> {
    if !config.roots.iter().any(|allowed| allowed == root) {
        return None;
    }
    let mut path = project_dir.join(&config.dir);
    for segment in root.split('.') {
        path.push(safe_file_name(segment));
    }
    path.push(format!("{}.rbxmx", safe_file_name(child)));
    Some(path)
}

fn build(
    dom: &mut WeakDom,
    parent: Ref,
    node: &MirrorInstance,
    ids: &mut HashMap<Ref, Ref>,
    pending: &mut Vec<(Ref, String, Ref)>,
) -> Ref {
    let mut builder = InstanceBuilder::new(node.class_name.as_str()).with_name(node.name.clone());
    for (key, value) in &node.properties {
        if !matches!(value, Variant::Ref(_)) {
            builder = builder.with_property(key.as_str(), value.clone());
        }
    }
    let new_ref = dom.insert(parent, builder);
    ids.insert(node.id, new_ref);
    for (key, value) in &node.properties {
        if let Variant::Ref(target) = value {
            pending.push((new_ref, key.clone(), *target));
        }
    }
    for child in &node.children {
        build(dom, new_ref, child, ids, pending);
    }
    new_ref
}

pub fn write(path: &Path, tree: &MirrorInstance) -> anyhow::Result<()> {
    let mut dom = WeakDom::new(InstanceBuilder::new("DataModel"));
    let root = dom.root_ref();
    let mut ids = HashMap::new();
    let mut pending = Vec::new();
    let top = build(&mut dom, root, tree, &mut ids, &mut pending);
    for (instance, key, target) in pending {
        let mapped = ids.get(&target).copied().unwrap_or_else(Ref::none);
        if let Some(instance) = dom.get_by_ref_mut(instance) {
            instance
                .properties
                .insert(key.as_str().into(), Variant::Ref(mapped));
        }
    }
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let file = BufWriter::new(fs::File::create(path)?);
    rbx_xml::to_writer_default(file, &dom, &[top])?;
    Ok(())
}

pub fn remove(path: &Path) -> anyhow::Result<bool> {
    if path.exists() {
        fs::remove_file(path)?;
        return Ok(true);
    }
    Ok(false)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::web::util::deserialize_msgpack;
    use serde_json::json;

    fn encode(value: serde_json::Value) -> Vec<u8> {
        let mut bytes = Vec::new();
        let mut serializer = rmp_serde::Serializer::new(&mut bytes)
            .with_struct_map()
            .with_human_readable();
        serde::Serialize::serialize(&value, &mut serializer).unwrap();
        bytes
    }

    fn config() -> MirrorConfig {
        MirrorConfig {
            roots: vec!["ReplicatedStorage.Assets".to_owned()],
            dir: "studio".to_owned(),
        }
    }

    #[test]
    fn rejects_unlisted_roots_and_cleans_names() {
        let dir = Path::new("/project");
        assert!(target_path(dir, &config(), "ServerStorage", "Thing").is_none());
        let path = target_path(dir, &config(), "ReplicatedStorage.Assets", "../Evil/Name").unwrap();
        assert_eq!(
            path,
            Path::new("/project/studio/ReplicatedStorage/Assets/___Evil_Name.rbxmx")
        );
    }

    #[test]
    fn writes_a_plugin_tree_with_internal_refs() {
        let session_id = SessionId::new();
        let body = encode(json!({
            "sessionId": session_id,
            "root": "ReplicatedStorage.Assets",
            "child": "Crate",
            "tree": {
                "id": "00000000000000000000000000000001",
                "className": "Model",
                "name": "Crate",
                "properties": {
                    "PrimaryPart": { "Ref": "00000000000000000000000000000002" }
                },
                "children": [{
                    "id": "00000000000000000000000000000002",
                    "className": "Part",
                    "name": "Base",
                    "properties": {
                        "Anchored": { "Bool": true },
                        "Size": { "Vector3": [4.0, 1.0, 2.0] }
                    },
                    "children": []
                }]
            }
        }));
        let request: MirrorRequest = deserialize_msgpack(&body).unwrap();
        let temp = tempfile::tempdir().unwrap();
        let path = target_path(temp.path(), &config(), &request.root, &request.child).unwrap();
        write(&path, request.tree.as_ref().unwrap()).unwrap();

        let dom = rbx_xml::from_reader_default(fs::File::open(&path).unwrap()).unwrap();
        let model = dom.get_by_ref(dom.root().children()[0]).unwrap();
        assert_eq!(model.name, "Crate");
        let base_ref = model.children()[0];
        assert_eq!(dom.get_by_ref(base_ref).unwrap().name, "Base");
        assert_eq!(
            model.properties.get(&"PrimaryPart".into()),
            Some(&Variant::Ref(base_ref))
        );

        assert!(remove(&path).unwrap());
        assert!(!path.exists());
    }
}
