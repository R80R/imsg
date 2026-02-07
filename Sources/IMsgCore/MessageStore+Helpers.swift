import Foundation
import SQLite

extension MessageStore {
  static func detectAttributedBody(connection: Connection) -> Bool {
    do {
      let rows = try connection.prepare("PRAGMA table_info(message)")
      for row in rows {
        if let name = row[1] as? String,
          name.caseInsensitiveCompare("attributedBody") == .orderedSame
        {
          return true
        }
      }
    } catch {
      return false
    }
    return false
  }

  static func detectDestinationCallerID(connection: Connection) -> Bool {
    do {
      let rows = try connection.prepare("PRAGMA table_info(message)")
      for row in rows {
        if let name = row[1] as? String,
          name.caseInsensitiveCompare("destination_caller_id") == .orderedSame
        {
          return true
        }
      }
    } catch {
      return false
    }
    return false
  }

  static func detectAudioMessageColumn(connection: Connection) -> Bool {
    do {
      let rows = try connection.prepare("PRAGMA table_info(message)")
      for row in rows {
        if let name = row[1] as? String,
          name.caseInsensitiveCompare("is_audio_message") == .orderedSame
        {
          return true
        }
      }
    } catch {
      return false
    }
    return false
  }

  static func detectAttachmentUserInfo(connection: Connection) -> Bool {
    do {
      let rows = try connection.prepare("PRAGMA table_info(attachment)")
      for row in rows {
        if let name = row[1] as? String,
          name.caseInsensitiveCompare("user_info") == .orderedSame
        {
          return true
        }
      }
    } catch {
      return false
    }
    return false
  }

  static func enhance(error: Error, path: String) -> Error {
    let message = String(describing: error).lowercased()
    if message.contains("out of memory (14)") || message.contains("authorization denied")
      || message.contains("unable to open database") || message.contains("cannot open")
    {
      return IMsgError.permissionDenied(path: path, underlying: error)
    }
    return error
  }

  static func appleEpoch(_ date: Date) -> Int64 {
    let seconds = date.timeIntervalSince1970 - MessageStore.appleEpochOffset
    return Int64(seconds * 1_000_000_000)
  }

  func appleDate(from value: Int64?) -> Date {
    guard let value else { return Date(timeIntervalSince1970: MessageStore.appleEpochOffset) }
    return Date(
      timeIntervalSince1970: (Double(value) / 1_000_000_000) + MessageStore.appleEpochOffset)
  }

  func stringValue(_ binding: Binding?) -> String {
    return binding as? String ?? ""
  }

  func int64Value(_ binding: Binding?) -> Int64? {
    if let value = binding as? Int64 { return value }
    if let value = binding as? Int { return Int64(value) }
    if let value = binding as? Double { return Int64(value) }
    return nil
  }

  func intValue(_ binding: Binding?) -> Int? {
    if let value = binding as? Int { return value }
    if let value = binding as? Int64 { return Int(value) }
    if let value = binding as? Double { return Int(value) }
    return nil
  }

  func boolValue(_ binding: Binding?) -> Bool {
    if let value = binding as? Bool { return value }
    if let value = intValue(binding) { return value != 0 }
    return false
  }

  func dataValue(_ binding: Binding?) -> Data {
    if let blob = binding as? Blob {
      return Data(blob.bytes)
    }
    return Data()
  }

  func normalizeAssociatedGUID(_ guid: String) -> String {
    guard !guid.isEmpty else { return "" }
    guard let slash = guid.lastIndex(of: "/") else { return guid }
    let nextIndex = guid.index(after: slash)
    guard nextIndex < guid.endIndex else { return guid }
    return String(guid[nextIndex...])
  }

  func replyToGUID(associatedGuid: String, associatedType: Int?) -> String? {
    let normalized = normalizeAssociatedGUID(associatedGuid)
    guard !normalized.isEmpty else { return nil }
    if let type = associatedType, ReactionType.isReaction(type) {
      return nil
    }
    return normalized
  }

  /// Resolve an `associated_message_guid` to the target message's ROWID, text, and sender.
  /// Used for tapback/reaction resolution. Must be called inside `withConnection`.
  func resolveAssociatedMessage(associatedGuid: String, associatedType: Int?, db: Connection) throws -> TapbackInfo? {
    guard let associatedType = associatedType, ReactionType.isReaction(associatedType) else { return nil }
    let normalizedGUID = normalizeAssociatedGUID(associatedGuid)
    guard !normalizedGUID.isEmpty else { return nil }

    let isRemoval = ReactionType.isReactionRemove(associatedType)
    let addType = isRemoval ? associatedType - 1000 : associatedType

    // For custom emoji (type 2006), extract emoji from the message text
    // For now, pass nil — custom emoji extraction would need the tapback message's own text
    let reactionType: ReactionType?
    if addType == 2006 {
      reactionType = .custom("🫥")  // Placeholder for custom emoji
    } else {
      reactionType = ReactionType(rawValue: addType)
    }
    guard let reaction = reactionType else { return nil }

    let bodyColumn = hasAttributedBody ? "m.attributedBody" : "NULL"
    let sql = """
      SELECT m.ROWID, IFNULL(m.text, '') AS text, IFNULL(h.id, '') AS sender,
             m.is_from_me, \(bodyColumn) AS body
      FROM message m
      LEFT JOIN handle h ON m.handle_id = h.ROWID
      WHERE m.guid = ?
      LIMIT 1
      """
    for row in try db.prepare(sql, [normalizedGUID]) {
      let rowID = int64Value(row[0]) ?? 0
      var text = stringValue(row[1])
      let sender = stringValue(row[2])
      let isFromMe = boolValue(row[3])
      let body = dataValue(row[4])
      if text.isEmpty {
        text = TypedStreamParser.parseAttributedBody(body)
      }
      let resolvedSender = sender.isEmpty ? (isFromMe ? "me" : "") : sender
      return TapbackInfo(
        reactionType: reaction,
        isRemoval: isRemoval,
        targetMessageID: rowID,
        targetMessageText: text,
        targetMessageSender: resolvedSender
      )
    }
    return nil
  }

  /// Resolve a `thread_originator_guid` to its originator message's ROWID, text, and sender handle.
  /// Must be called inside `withConnection` — accepts the db connection directly.
  func resolveThreadOriginator(guid: String, db: Connection) throws -> ReplyContext? {
    guard !guid.isEmpty else { return nil }
    let bodyColumn = hasAttributedBody ? "m.attributedBody" : "NULL"
    let sql = """
      SELECT m.ROWID, IFNULL(m.text, '') AS text, IFNULL(h.id, '') AS sender,
             m.is_from_me, \(bodyColumn) AS body
      FROM message m
      LEFT JOIN handle h ON m.handle_id = h.ROWID
      WHERE m.guid = ?
      LIMIT 1
      """
    for row in try db.prepare(sql, [guid]) {
      let rowID = int64Value(row[0]) ?? 0
      var text = stringValue(row[1])
      let sender = stringValue(row[2])
      let isFromMe = boolValue(row[3])
      let body = dataValue(row[4])
      if text.isEmpty {
        text = TypedStreamParser.parseAttributedBody(body)
      }
      // If sender is empty and message is from me, use "me" as indicator
      let resolvedSender = sender.isEmpty ? (isFromMe ? "me" : "") : sender
      return ReplyContext(id: rowID, text: text, sender: resolvedSender)
    }
    return nil
  }
}
