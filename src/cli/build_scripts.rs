use std::{
    fs,
    io::BufWriter,
    path::{Path, PathBuf},
};

use anyhow::Context;
use clap::Parser;
use rbx_dom_weak::{InstanceBuilder, WeakDom};

/// Packs script files into one model file under a Folder named Scripts, one
/// script per file, named and typed the way Rojo would sync them.
#[derive(Debug, Parser)]
pub struct BuildScriptsCommand {
    /// Script files to pack.
    #[clap(required = true)]
    pub files: Vec<PathBuf>,

    /// Model file to write, `.rbxm` or `.rbxmx`.
    #[clap(long, short)]
    pub output: PathBuf,
}

fn classify(path: &Path) -> anyhow::Result<(&'static str, String)> {
    let file_name = path
        .file_name()
        .and_then(|name| name.to_str())
        .with_context(|| format!("{} has no file name", path.display()))?;
    let (class, stem) = [
        (".server.luau", "Script"),
        (".server.lua", "Script"),
        (".client.luau", "LocalScript"),
        (".client.lua", "LocalScript"),
        (".luau", "ModuleScript"),
        (".lua", "ModuleScript"),
    ]
    .iter()
    .find_map(|(suffix, class)| file_name.strip_suffix(suffix).map(|stem| (*class, stem)))
    .with_context(|| format!("{} is not a .lua or .luau script", path.display()))?;
    let name = if stem == "init" {
        path.parent()
            .and_then(|parent| parent.file_name())
            .and_then(|name| name.to_str())
            .unwrap_or("init")
            .to_owned()
    } else {
        stem.to_owned()
    };
    Ok((class, name))
}

pub fn build_dom(files: &[PathBuf]) -> anyhow::Result<WeakDom> {
    let mut dom = WeakDom::new(InstanceBuilder::new("Folder").with_name("Scripts"));
    let root = dom.root_ref();
    for file in files {
        let (class, name) = classify(file)?;
        let source = fs::read_to_string(file)
            .with_context(|| format!("Could not read {}", file.display()))?;
        dom.insert(
            root,
            InstanceBuilder::new(class)
                .with_name(name)
                .with_property("Source", source),
        );
    }
    Ok(dom)
}

impl BuildScriptsCommand {
    pub fn run(self) -> anyhow::Result<()> {
        let dom = build_dom(&self.files)?;
        let writer = BufWriter::new(
            fs::File::create(&self.output)
                .with_context(|| format!("Could not create {}", self.output.display()))?,
        );
        let roots = [dom.root_ref()];
        match self.output.extension().and_then(|ext| ext.to_str()) {
            Some("rbxmx") => rbx_xml::to_writer_default(writer, &dom, &roots)?,
            _ => rbx_binary::to_writer(writer, &dom, &roots)?,
        }
        println!(
            "Packed {} script(s) into {}",
            self.files.len(),
            self.output.display()
        );
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_and_types_scripts_like_rojo() {
        let temp = tempfile::tempdir().unwrap();
        let configs = temp.path().join("Configs");
        fs::create_dir_all(&configs).unwrap();
        let init = configs.join("init.luau");
        let server = temp.path().join("Main.server.luau");
        let client = temp.path().join("Hud.client.lua");
        let module = temp.path().join("Utils.luau");
        for (path, text) in [
            (&init, "return {}"),
            (&server, "print(1)"),
            (&client, "print(2)"),
            (&module, "return 3"),
        ] {
            fs::write(path, text).unwrap();
        }
        let dom = build_dom(&[init, server, client, module]).unwrap();
        let found: Vec<(String, String)> = dom
            .root()
            .children()
            .iter()
            .map(|child| {
                let instance = dom.get_by_ref(*child).unwrap();
                (instance.name.clone(), instance.class.to_string())
            })
            .collect();
        assert_eq!(
            found,
            vec![
                ("Configs".to_owned(), "ModuleScript".to_owned()),
                ("Main".to_owned(), "Script".to_owned()),
                ("Hud".to_owned(), "LocalScript".to_owned()),
                ("Utils".to_owned(), "ModuleScript".to_owned()),
            ]
        );
    }
}
