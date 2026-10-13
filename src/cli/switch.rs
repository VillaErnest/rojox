use std::{
    env, fs,
    net::{Ipv4Addr, SocketAddr, TcpStream},
    path::PathBuf,
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

use anyhow::{bail, Context};
use clap::Parser;
use serde::{Deserialize, Serialize};

const DEFAULT_PORT: u16 = 34872;
const VALUE_FLAGS: [&str; 4] = ["--address", "--port", "--allowed-hosts", "--sourcemap"];

#[derive(Debug, Serialize, Deserialize)]
pub struct ServeRecord {
    pub pid: u32,
    pub cwd: PathBuf,
    pub args: Vec<String>,
}

fn state_dir() -> anyhow::Result<PathBuf> {
    let home = env::var_os("HOME").context("HOME is not set")?;
    Ok(PathBuf::from(home).join(".cache").join("rojox"))
}

fn record_path(port: u16) -> anyhow::Result<PathBuf> {
    Ok(state_dir()?.join(format!("serve-{port}.json")))
}

pub fn remember_serve(port: u16) {
    let record = ServeRecord {
        pid: std::process::id(),
        cwd: env::current_dir().unwrap_or_default(),
        args: env::args().skip(1).collect(),
    };
    let result = record_path(port).and_then(|path| {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::write(&path, serde_json::to_vec_pretty(&record)?)?;
        Ok(())
    });
    if let Err(err) = result {
        log::warn!("Could not record this serve for `rojox switch`: {err}");
    }
}

fn swap_project(args: &[String], project: &str) -> Vec<String> {
    let mut swapped = Vec::with_capacity(args.len() + 1);
    let mut replaced = false;
    let mut skip_value = false;
    let mut seen_serve = false;
    for arg in args {
        if !seen_serve {
            swapped.push(arg.clone());
            seen_serve = arg == "serve";
            continue;
        }
        if skip_value {
            swapped.push(arg.clone());
            skip_value = false;
            continue;
        }
        if VALUE_FLAGS.contains(&arg.as_str()) {
            swapped.push(arg.clone());
            skip_value = true;
            continue;
        }
        if !arg.starts_with('-') && !replaced {
            swapped.push(project.to_owned());
            replaced = true;
            continue;
        }
        swapped.push(arg.clone());
    }
    if !replaced {
        swapped.push(project.to_owned());
    }
    swapped
}

fn port_open(port: u16) -> bool {
    let address = SocketAddr::from((Ipv4Addr::LOCALHOST, port));
    TcpStream::connect_timeout(&address, Duration::from_millis(200)).is_ok()
}

/// Restarts the `rojox serve` running on a port with a different project file,
/// keeping its other options. A connected Rojox plugin reconnects by itself.
#[derive(Debug, Parser)]
pub struct SwitchCommand {
    /// Project file to serve instead.
    pub project: String,

    /// Port of the running serve. Defaults to 34872.
    #[clap(long)]
    pub port: Option<u16>,
}

impl SwitchCommand {
    pub fn run(self) -> anyhow::Result<()> {
        let port = self.port.unwrap_or(DEFAULT_PORT);
        let path = record_path(port)?;
        let record: ServeRecord = serde_json::from_slice(
            &fs::read(&path).with_context(|| format!("No rojox serve recorded on port {port}"))?,
        )?;

        if port_open(port) {
            let status = Command::new("kill")
                .arg(record.pid.to_string())
                .status()
                .context("Could not run kill")?;
            if !status.success() {
                bail!("Could not stop the serve with pid {}", record.pid);
            }
            let deadline = Instant::now() + Duration::from_secs(5);
            while port_open(port) {
                if Instant::now() > deadline {
                    bail!("The old serve on port {port} did not stop in time");
                }
                thread::sleep(Duration::from_millis(100));
            }
        }

        let args = swap_project(&record.args, &self.project);
        let log_path = state_dir()?.join(format!("serve-{port}.log"));
        let log = fs::File::create(&log_path)?;
        Command::new(env::current_exe()?)
            .args(&args)
            .current_dir(&record.cwd)
            .stdin(Stdio::null())
            .stdout(log.try_clone()?)
            .stderr(log)
            .spawn()
            .context("Could not start the new serve")?;

        println!(
            "Serving {} on port {port}; output goes to {}",
            self.project,
            log_path.display()
        );
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn strings(values: &[&str]) -> Vec<String> {
        values.iter().map(|value| value.to_string()).collect()
    }

    #[test]
    fn swaps_only_the_project_and_keeps_options() {
        let original = strings(&[
            "serve",
            "default.project.json",
            "--sourcemap",
            "sourcemap.json",
            "--sourcemap-non-scripts",
        ]);
        assert_eq!(
            swap_project(&original, "local.project.json"),
            strings(&[
                "serve",
                "local.project.json",
                "--sourcemap",
                "sourcemap.json",
                "--sourcemap-non-scripts",
            ])
        );
        let flag_first = strings(&["serve", "--port", "34872", "default.project.json"]);
        assert_eq!(
            swap_project(&flag_first, "local.project.json"),
            strings(&["serve", "--port", "34872", "local.project.json"])
        );
        let no_project = strings(&["serve", "--sourcemap", "map.json"]);
        assert_eq!(
            swap_project(&no_project, "local.project.json"),
            strings(&["serve", "--sourcemap", "map.json", "local.project.json"])
        );
    }
}
