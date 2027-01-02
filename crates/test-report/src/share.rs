//! Results on a branch of their own on the remote, so that machines can
//! compare them. The branch shares no history with the others, and the
//! working tree and the index are left alone.

use std::fs;
use std::io::Write;
use std::path::Path;
use std::process::{Command, Stdio};

use crate::Results;

const BRANCH: &str = "test-results";
/// The other machine may push at the same time.
const TRIES: usize = 3;

fn git(repo: &Path, args: &[&str], input: Option<&[u8]>) -> Result<Vec<u8>, String> {
    let mut child = Command::new("git")
        .arg("-C")
        .arg(repo)
        .args(args)
        .stdin(if input.is_some() {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("git: {e}"))?;
    if let (Some(input), Some(mut stdin)) = (input, child.stdin.take()) {
        stdin.write_all(input).map_err(|e| format!("git: {e}"))?;
    }
    let out = child.wait_with_output().map_err(|e| format!("git: {e}"))?;
    if out.status.success() {
        Ok(out.stdout)
    } else {
        Err(format!(
            "git {}: {}",
            args[0],
            String::from_utf8_lossy(&out.stderr).trim()
        ))
    }
}

fn line(repo: &Path, args: &[&str], input: Option<&[u8]>) -> Result<String, String> {
    let out = git(repo, args, input)?;
    Ok(String::from_utf8_lossy(&out).trim().to_string())
}

/// Push `file` and put the files of the other systems next to it.
pub fn share(repo: &Path, file: &Path) -> Result<(), String> {
    let bytes = fs::read(file).map_err(|e| format!("cannot read {}: {e}", file.display()))?;
    let results = Results::parse(&String::from_utf8_lossy(&bytes))?;
    let name = file
        .file_name()
        .and_then(|n| n.to_str())
        .ok_or("no file name")?;
    let message = format!(
        "{} {} {}",
        results.info("os"),
        results.info("commit"),
        results.info("date")
    );
    // From standard input: no conversion of line ends.
    let blob = line(repo, &["hash-object", "-w", "--stdin"], Some(&bytes))?;
    let mut tries = 0;
    let others = loop {
        tries += 1;
        let head = format!("refs/heads/{BRANCH}");
        let parent = if line(repo, &["ls-remote", "origin", &head], None)?.is_empty() {
            None
        } else {
            git(repo, &["fetch", "-q", "--no-tags", "origin", &head], None)?;
            Some(line(repo, &["rev-parse", "FETCH_HEAD"], None)?)
        };
        // "MODE blob HASH<TAB>NAME"
        let old = match &parent {
            Some(parent) => line(repo, &["ls-tree", parent], None)?,
            None => String::new(),
        };
        let others: Vec<String> = old
            .lines()
            .filter(|l| l.split_once('\t').is_some_and(|(_, n)| n != name))
            .map(str::to_string)
            .collect();
        let mut tree = others.join("\n");
        tree += &format!("\n100644 blob {blob}\t{name}\n");
        let tree = line(repo, &["mktree"], Some(tree.trim_start().as_bytes()))?;
        if let Some(parent) = &parent
            && line(repo, &["rev-parse", &format!("{parent}^{{tree}}")], None)? == tree
        {
            break others;
        }
        let mut args = vec!["commit-tree", &tree, "-m", &message];
        if let Some(parent) = &parent {
            args.extend(["-p", parent]);
        }
        let commit = line(repo, &args, None)?;
        // Never forced: a push in between is refused, and the next try
        // builds on it.
        match git(
            repo,
            &["push", "-q", "origin", &format!("{commit}:{head}")],
            None,
        ) {
            Ok(_) => break others,
            Err(e) if tries == TRIES => return Err(e),
            Err(_) => {}
        }
    };
    let dir = file.parent().ok_or("no directory")?;
    for other in others {
        let Some((what, name)) = other.split_once('\t') else {
            continue;
        };
        let (Some(hash), false) = (
            what.split(' ').nth(2).filter(|_| what.contains(" blob ")),
            name.contains(['/', '\\', '"']),
        ) else {
            continue;
        };
        let text = git(repo, &["cat-file", "blob", hash], None)?;
        fs::write(dir.join(name), text).map_err(|e| format!("cannot write {name}: {e}"))?;
    }
    println!("shared on the branch {BRANCH}: {message}");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    struct Dir(PathBuf);

    impl Drop for Dir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn two_machines() {
        let dir = Dir(std::env::temp_dir().join(format!("test-report-{}", std::process::id())));
        fs::create_dir_all(&dir.0).unwrap();
        let root = &dir.0;
        git(root, &["init", "-q", "--bare", "remote.git"], None).unwrap();
        let machine = |os: &str| {
            let repo = root.join(os);
            git(root, &["init", "-q", os], None).unwrap();
            for (key, value) in [
                ("remote.origin.url", "../remote.git"),
                ("user.name", "t"),
                ("user.email", "t@example.com"),
                ("core.autocrlf", "true"),
            ] {
                git(&repo, &["config", key, value], None).unwrap();
            }
            repo
        };
        let put = |repo: &Path, os: &str, commit: &str| {
            let file = repo.join(format!("{os}.txt"));
            fs::write(&file, format!("# os: {os}\n# commit: {commit}\n")).unwrap();
            share(repo, &file)
        };
        let (linux, windows) = (machine("linux"), machine("windows"));
        put(&linux, "linux", "1").unwrap();
        put(&windows, "windows", "1").unwrap();
        // The same again: no new commit.
        put(&windows, "windows", "1").unwrap();
        put(&linux, "linux", "2").unwrap();
        assert_eq!(
            fs::read_to_string(windows.join("linux.txt")).unwrap(),
            "# os: linux\n# commit: 1\n"
        );
        assert_eq!(
            fs::read_to_string(linux.join("windows.txt")).unwrap(),
            "# os: windows\n# commit: 1\n"
        );
        let remote = root.join("remote.git");
        assert_eq!(
            line(&remote, &["rev-list", "--count", BRANCH], None).unwrap(),
            "3"
        );
        // Nothing staged, no branch made.
        assert!(line(&linux, &["ls-files"], None).unwrap().is_empty());
        assert!(line(&linux, &["branch", "-a"], None).unwrap().is_empty());
    }
}
