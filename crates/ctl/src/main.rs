use std::env;
use std::process::ExitCode;

use cyberdeck_ctl::{
    action_for, format_response, parse_args, send_request, usage, Command, DEFAULT_CLIENT_TIMEOUT,
};

fn main() -> ExitCode {
    let raw_args: Vec<String> = env::args().skip(1).collect();
    let parsed = match parse_args(&raw_args) {
        Ok(args) => args,
        Err(err) => {
            eprintln!("error: {err}");
            eprintln!("{}", usage());
            return ExitCode::from(err.exit_code());
        }
    };

    if parsed.command == Command::Help {
        println!("{}", usage());
        return ExitCode::SUCCESS;
    }

    let Some(action) = action_for(&parsed.command) else {
        return ExitCode::SUCCESS;
    };

    let response = match send_request(&parsed.socket_path, action, DEFAULT_CLIENT_TIMEOUT) {
        Ok(resp) => resp,
        Err(err) => {
            if parsed.json {
                if let Ok(line) = serde_json::to_string(&serde_json::json!({
                    "ok": false,
                    "error": err.to_string(),
                })) {
                    eprintln!("{line}");
                } else {
                    eprintln!("error: {err}");
                }
            } else {
                eprintln!("error: {err}");
            }
            return ExitCode::from(err.exit_code());
        }
    };

    match format_response(&parsed.command, &response, parsed.json) {
        Ok(output) => {
            println!("{output}");
            ExitCode::SUCCESS
        }
        Err(err) => {
            if parsed.json {
                if let Ok(line) = serde_json::to_string(&serde_json::json!({
                    "ok": false,
                    "error": err.to_string(),
                })) {
                    eprintln!("{line}");
                } else {
                    eprintln!("error: {err}");
                }
            } else {
                eprintln!("error: {err}");
            }
            ExitCode::from(err.exit_code())
        }
    }
}
