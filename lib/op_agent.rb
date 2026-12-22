# frozen_string_literal: true

# op-agent: a per-user agent that shares the 1Password CLI sign-in state
# between terminals and tools.
module OpAgent
end

require_relative "op_agent/version"
require_relative "op_agent/errors"
require_relative "op_agent/native"
require_relative "op_agent/secure_fs"
require_relative "op_agent/log"
require_relative "op_agent/config"
require_relative "op_agent/protocol"
require_relative "op_agent/lock_marker"
require_relative "op_agent/command_policy"
require_relative "op_agent/process_runner"
require_relative "op_agent/account_list"
require_relative "op_agent/auth_error_classifier"
require_relative "op_agent/backends"
require_relative "op_agent/account_resolver"
require_relative "op_agent/auth_context"
require_relative "op_agent/account_session"
require_relative "op_agent/account_registry"
require_relative "op_agent/agent"
require_relative "op_agent/lifecycle"
require_relative "op_agent/client"
require_relative "op_agent/output"
require_relative "op_agent/env_file"
require_relative "op_agent/terminal_prompt"
require_relative "op_agent/secure_file_writer"
require_relative "op_agent/commands/inject"
require_relative "op_agent/output_masker"
require_relative "op_agent/masked_process"
require_relative "op_agent/commands/run"
require_relative "op_agent/commands/init"
require_relative "op_agent/completion"
require_relative "op_agent/cli/agent_command"
require_relative "op_agent/cli/op_command"
