# frozen_string_literal: true

require "json"
require "securerandom"

module OpAgent
  # The explicit locks that last across restarts: locks.json in the
  # runtime directory holds the user IDs of the locked accounts, and the
  # older lock marker, while it is there, locks every account.
  #
  # The marker is what earlier versions wrote for their single account,
  # and what a lock writes when it cannot tell the accounts' IDs, so that
  # a lock is never lost. Unlocking an account while it is there writes
  # every other account's ID to locks.json before removing it.
  #
  # IDs no longer in the configuration are kept, so that a label renamed
  # or an account left out for a while does not unlock it. Anything other
  # than a private regular file in the expected form is an error, which
  # callers treat as every account locked.
  class LockStore
    FILE_NAME = "locks.json"
    VERSION = 1
    MAX_SIZE = 1024 * 1024

    # +all+ is true while the marker locks every account.
    State = Data.define(:ids, :all) do
      def locked?(id) = all || ids.include?(id)
    end

    attr_reader :path, :marker

    def initialize(dir)
      @dir = dir
      @path = File.join(dir, FILE_NAME)
      @marker = LockMarker.new(dir)
      @mutex = Mutex.new
    end

    # Raises InsecurePathError when either file cannot be trusted.
    def read
      State.new(ids: read_ids, all: @marker.locked?)
    end

    # Adds the IDs of accounts locked.
    def add(ids)
      @mutex.synchronize { write(read_ids | ids) }
    end

    # Locks every account, whatever their IDs.
    def lock_all
      @mutex.synchronize { @marker.create! }
    end

    # Removes the marker for the single account of a configuration whose
    # account cannot be identified, as earlier versions did. Returns false,
    # leaving it, when accounts are locked by ID.
    def remove_marker
      @mutex.synchronize do
        empty = read_ids.empty?
        @marker.remove! if empty
        empty
      end
    end

    # Removes the ID of an account unlocked; +all_ids+ are those of every
    # configured account, which stay locked if the marker locked them.
    # When the new file cannot be confirmed, the locked set is written back
    # as far as that works, as the caller keeps the account locked.
    def remove(id, all_ids:)
      @mutex.synchronize do
        all = @marker.locked?
        ids = all ? read_ids | all_ids : read_ids
        begin
          write(ids - [id])
        rescue InsecurePathError, SystemCallError
          write_back(ids)
          raise
        end
        @marker.remove! if all
      end
    end

    private

    def read_ids
      data = parse(read_file)
      return [] if data.nil?

      ids = data["locked_accounts"] if data.is_a?(Hash) && data["version"] == VERSION
      valid = ids.is_a?(Array) && ids.all? { |id| id.is_a?(String) && id.match?(AccountList::ID_PATTERN) }
      raise InsecurePathError, "#{path} is not in the expected form" unless valid

      ids.uniq
    end

    def read_file
      stat = File.lstat(path)
    rescue Errno::ENOENT
      nil
    rescue SystemCallError => e
      raise InsecurePathError, "cannot inspect #{path}: #{e.message}"
    else
      SecureFS.verify_private_file!(path, stat)
      raise InsecurePathError, "#{path} is too large" if stat.size > MAX_SIZE

      File.open(path, File::RDONLY | File::NOFOLLOW, &:read)
    end

    def parse(content)
      return nil if content.nil?

      JSON.parse(content)
    rescue JSON::ParserError
      raise InsecurePathError, "#{path} is not in the expected form"
    end

    # Replaces the file with a complete new one: written and synced under a
    # temporary name, renamed into place, and the directory synced.
    def write(ids)
      temp = File.join(@dir, ".#{FILE_NAME}.#{SecureRandom.hex(6)}.tmp")
      File.open(temp, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |file|
        file.write(JSON.generate({ "version" => VERSION, "locked_accounts" => ids.sort }))
        file.fsync
      end
      File.rename(temp, path)
      temp = nil
      sync_dir
      verify!(ids)
    ensure
      File.unlink(temp) if temp && File.exist?(temp)
    end

    def write_back(ids)
      write(ids)
    rescue InsecurePathError, SystemCallError
      nil
    end

    def verify!(ids)
      return if read_ids.sort == ids.uniq.sort

      raise InsecurePathError, "#{path} does not hold what was written"
    end

    def sync_dir
      File.open(@dir, File::RDONLY, &:fsync)
    rescue SystemCallError
      # Some file systems do not support fsync on directories.
      nil
    end
  end
end
