module TakeoffTool
  module ScanBackup

    # Backups go in the user data folder, not the extension's install folder
    # (which is replaced on update and may be read-only).
    def self.backup_dir
      @backup_dir ||= File.join(TakeoffTool.user_data_dir, 'backups')
    end
    MAX_BACKUPS = 3 unless defined?(MAX_BACKUPS)

    # ═══════════════════════════════════════════════════════════
    # save — Write current scan state to a JSON backup file
    #
    # Called after scan completion and after batch reclassifications.
    # Keeps only the last MAX_BACKUPS files per model.
    # ═══════════════════════════════════════════════════════════

    def self.save
      require 'json'
      model = Sketchup.active_model
      return unless model

      sr = TakeoffTool.scan_results
      return if sr.nil? || sr.empty?

      ca = TakeoffTool.category_assignments || {}
      cca = TakeoffTool.cost_code_assignments || {}

      model_name = sanitize_name(model_name_for(model))
      timestamp = Time.now.strftime('%Y%m%d_%H%M%S')
      filename = "scan_backup_#{model_name}_#{timestamp}.json"
      path = File.join(backup_dir, filename)

      require 'fileutils'
      FileUtils.mkdir_p(backup_dir)

      # Entity ids are only valid for this session; record each one's
      # persistent id so a restore in a later session can translate them.
      eid_to_pid = {}
      model.definitions.each do |defn|
        next if defn.image?
        defn.instances.each do |inst|
          eid_to_pid[inst.entityID.to_s] = inst.persistent_id.to_s if inst.respond_to?(:persistent_id)
        end
      end

      data = {
        'version' => 2,
        'eid_to_pid' => eid_to_pid,
        'timestamp' => Time.now.to_i,
        'timestamp_str' => Time.now.strftime('%Y-%m-%d %H:%M:%S'),
        'model_name' => model_name,
        'model_path' => model.path,
        'scan_count' => sr.length,
        'category_assignments' => stringify_keys(ca),
        'cost_code_assignments' => stringify_keys(cca),
        'scan_results' => sr.map { |r| serialize_result(r) }
      }

      File.write(path, JSON.generate(data))
      prune_backups(model_name)
      puts "ScanBackup: Saved #{sr.length} results to #{filename}"
    rescue => e
      puts "ScanBackup: Error saving: #{e.message}"
    end

    # ═══════════════════════════════════════════════════════════
    # check_for_recovery — Called on startup after load_scan_from_model
    #
    # Compares the newest backup timestamp with the .skp file's
    # modification time. If backup is newer, the user likely made
    # changes (reclassifications) that weren't saved before a crash.
    # Prompts the user to restore.
    # ═══════════════════════════════════════════════════════════

    def self.check_for_recovery
      model = Sketchup.active_model
      return unless model
      # Only check for models that have been saved to disk
      return if model.path.nil? || model.path.empty?
      return unless File.exist?(model.path)

      model_name = sanitize_name(model_name_for(model))
      backups = find_backups(model_name)
      return if backups.empty?

      # Newest backup that belongs to this exact file and can be mapped back
      # onto this session's entities (version 2+ carries persistent ids).
      latest = backups.reverse.find { |f| usable_for?(f, model) }
      return unless latest
      backup_mtime = File.mtime(latest).to_i
      model_mtime = File.mtime(model.path).to_i

      # Also check the scan_time attribute saved inside the model
      saved_scan_time = (model.get_attribute('FormAndField', 'scan_time') || 0).to_i
      latest_model_save = [model_mtime, saved_scan_time].max

      # Only prompt if backup is strictly newer
      return if backup_mtime <= latest_model_save

      time_str = Time.at(backup_mtime).strftime('%Y-%m-%d %H:%M:%S')
      result = UI.messagebox(
        "Unsaved scan data found from #{time_str}.\nRestore?",
        MB_YESNO
      )

      restore(latest) if result == IDYES
    rescue => e
      puts "ScanBackup: Error checking recovery: #{e.message}"
    end

    # ═══════════════════════════════════════════════════════════
    # restore — Load scan data from a backup JSON file
    # ═══════════════════════════════════════════════════════════

    def self.restore(path)
      require 'json'
      raw = File.read(path)
      data = JSON.parse(raw)

      # The backup's entity ids belong to the session that wrote it. Translate
      # each one through its persistent id to this session's id; anything
      # that no longer exists in the model is dropped.
      eid_to_pid = data['eid_to_pid']
      unless eid_to_pid.is_a?(Hash)
        UI.messagebox("This backup was written by an older version and cannot be matched to the model's entities.")
        return
      end
      pid_to_eid = TakeoffTool.build_persistent_id_map(Sketchup.active_model)
      remap = translate_ids(eid_to_pid, pid_to_eid)

      # Restore category assignments (keys are entity IDs as strings in JSON)
      ca = {}
      (data['category_assignments'] || {}).each { |k, v| (ne = remap[k.to_i]) && ca[ne] = v }
      TakeoffTool.category_assignments = ca

      # Restore cost code assignments
      cca = {}
      (data['cost_code_assignments'] || {}).each { |k, v| (ne = remap[k.to_i]) && cca[ne] = v }
      TakeoffTool.cost_code_assignments = cca

      # Restore scan results
      dropped = 0
      sr = []
      (data['scan_results'] || []).each do |raw_r|
        r = deserialize_result(raw_r)
        ne = remap[r[:entity_id].to_i]
        if ne
          r[:entity_id] = ne
          sr << r
        else
          dropped += 1
        end
      end
      TakeoffTool.scan_results = sr
      TakeoffTool.invalidate_entity_cache if TakeoffTool.respond_to?(:invalidate_entity_cache)
      puts "ScanBackup: #{dropped} backed-up results no longer match an entity and were skipped" if dropped > 0

      # Persist to entity attributes so a future .skp save captures it
      TakeoffTool.save_scan_to_model

      count = sr.length
      puts "ScanBackup: Restored #{count} results from #{File.basename(path)}"
      UI.messagebox("Restored #{count} scan results from backup.")

      # Reload supporting data and open dashboard
      TakeoffTool.load_saved_assignments
      TakeoffTool.load_master_categories
      TakeoffTool.load_master_subcategories
      TakeoffTool.load_manual_measurements
      TakeoffTool.open_dashboard if count > 0
    rescue => e
      puts "ScanBackup: Error restoring: #{e.message}"
      UI.messagebox("Error restoring backup: #{e.message}")
    end

    # ═══════════════════════════════════════════════════════════
    # Private helpers
    # ═══════════════════════════════════════════════════════════

    private

    def self.serialize_result(r)
      h = {}
      r.each do |k, v|
        key = k.to_s
        if k == :parsed && v.is_a?(Hash)
          h[key] = {}
          v.each do |pk, pv|
            h[key][pk.to_s] = pv.is_a?(Symbol) ? pv.to_s : pv
          end
        elsif v.is_a?(Symbol)
          h[key] = v.to_s
        else
          h[key] = v
        end
      end
      h
    end

    SYMBOL_FIELDS = %w[source].freeze unless defined?(SYMBOL_FIELDS)
    PARSED_SYMBOL_FIELDS = %w[confidence].freeze unless defined?(PARSED_SYMBOL_FIELDS)

    def self.deserialize_result(h)
      r = {}
      h.each do |k, v|
        key = k.to_sym
        if k == 'parsed' && v.is_a?(Hash)
          parsed = {}
          v.each do |pk, pv|
            sym = pk.to_sym
            if PARSED_SYMBOL_FIELDS.include?(pk) && pv.is_a?(String)
              parsed[sym] = pv.to_sym
            else
              parsed[sym] = pv
            end
          end
          r[key] = parsed
        elsif SYMBOL_FIELDS.include?(k) && v.is_a?(String)
          r[key] = v.to_sym
        else
          r[key] = v
        end
      end
      r
    end

    def self.stringify_keys(hash)
      result = {}
      hash.each { |k, v| result[k.to_s] = v }
      result
    end

    def self.sanitize_name(name)
      name.gsub(/[^a-zA-Z0-9_-]/, '_')[0..40]
    end

    def self.model_name_for(model)
      if model.path && !model.path.empty?
        File.basename(model.path, '.skp')
      else
        'Untitled'
      end
    end

    # Backups for exactly this model name. The timestamp part is matched
    # explicitly so "House" does not pick up "House_v2" backups.
    def self.find_backups(model_name)
      pattern = File.join(backup_dir, "scan_backup_#{model_name}_*.json")
      exact = /\Ascan_backup_#{Regexp.escape(model_name)}_\d{8}_\d{6}\.json\z/
      Dir.glob(pattern).select { |f| File.basename(f) =~ exact }.sort
    end

    # old entityID (Integer) → current entityID, via persistent ids.
    def self.translate_ids(eid_to_pid, pid_to_eid)
      remap = {}
      eid_to_pid.each do |old_eid, pid|
        cur = pid_to_eid[pid.to_s]
        remap[old_eid.to_i] = cur if cur
      end
      remap
    end

    def self.same_path?(a, b)
      norm = lambda { |p| File.expand_path(p.to_s).tr('\\', '/').downcase }
      !a.to_s.empty? && !b.to_s.empty? && norm.call(a) == norm.call(b)
    end

    # A backup can be offered only if it was written for this file (two
    # projects can share a file name) and carries persistent ids.
    def self.usable_for?(backup_path, model)
      require 'json'
      data = JSON.parse(File.read(backup_path))
      data['eid_to_pid'].is_a?(Hash) && same_path?(data['model_path'], model.path)
    rescue
      false
    end

    def self.prune_backups(model_name)
      backups = find_backups(model_name)
      while backups.length > MAX_BACKUPS
        old = backups.shift
        File.delete(old) rescue nil
        puts "ScanBackup: Pruned old backup #{File.basename(old)}"
      end
    end
  end
end
