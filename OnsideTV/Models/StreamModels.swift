import Foundation

nonisolated struct EPGProgram: Identifiable, Codable, Sendable {
    var id = UUID()
    let channelID: String
    let title: String
    let description: String?
    let start: Date
    let stop: Date
    /// XMLTV `<icon src>` for this programme — the still most providers ship
    /// with the guide. Optional so guide caches written before this field
    /// existed still decode.
    var image: String? = nil
    /// Which episode, when the guide says: its number, or else its own
    /// title. Tells a repeat from a new one for series recording.
    var episode: String? = nil
}

nonisolated struct StreamChannel: Identifiable, Codable, Hashable, Equatable, Sendable {
    var id: Int; 
    var name: String {
        didSet {
            updateComputedProperties()
        }
    }
    var streamURL: String; let icon: String?; var categoryID: Int; var originalName: String? = nil
    var epgID: String? = nil
    var hasArchive: Bool = false
    /// How many days back the provider keeps, when it says.
    var archiveDays: Int? = nil
    var originalID: Int? = nil 
    var accountID: UUID? = nil 
    
    
    var width: Int?
    var height: Int?
    
    var searchNormalizedName: String = ""
    var qualityScore: Int = 0
    
    enum CodingKeys: String, CodingKey { 
        case id = "stream_id", name = "name", displayName = "stream_display_name", 
             streamURL = "stream_url", icon = "stream_icon", categoryID = "category_id", 
             epgID = "epg_channel_id", tvArchive = "tv_archive", archiveDays = "tv_archive_duration",
             originalID = "original_id_local", accountID = "account_id_local",
             width = "width", height = "height"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeFlexibleID(forKey: .id)
        self.categoryID = try c.decodeFlexibleID(forKey: .categoryID)
        if let n = try? c.decode(String.self, forKey: .name) { self.name = n } else if let dn = try? c.decode(String.self, forKey: .displayName) { self.name = dn } else { self.name = "Unknown Channel" }
        self.streamURL = (try? c.decode(String.self, forKey: .streamURL)) ?? ""
        self.icon = try? c.decode(String?.self, forKey: .icon)
        self.epgID = try? c.decodeIfPresent(String.self, forKey: .epgID)
        self.originalID = try? c.decodeIfPresent(Int.self, forKey: .originalID)
        self.accountID = try? c.decodeIfPresent(UUID.self, forKey: .accountID)
        
        self.width = try? c.decodeIfPresent(Int.self, forKey: .width)
        self.height = try? c.decodeIfPresent(Int.self, forKey: .height)
        
        if let archiveStr = try? c.decodeIfPresent(String.self, forKey: .tvArchive) {
            self.hasArchive = archiveStr == "1"
        } else if let archiveInt = try? c.decodeIfPresent(Int.self, forKey: .tvArchive) {
            self.hasArchive = archiveInt == 1
        }
        if let days = try? c.decodeIfPresent(Int.self, forKey: .archiveDays) { self.archiveDays = days }
        else if let text = try? c.decodeIfPresent(String.self, forKey: .archiveDays) { self.archiveDays = Int(text) }
        
        updateComputedProperties()
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(streamURL, forKey: .streamURL)
        try container.encode(icon, forKey: .icon)
        try container.encode(categoryID, forKey: .categoryID)
        try container.encode(epgID, forKey: .epgID)
        try container.encode(hasArchive ? 1 : 0, forKey: .tvArchive)
        try container.encodeIfPresent(archiveDays, forKey: .archiveDays)
        try container.encodeIfPresent(originalID, forKey: .originalID)
        try container.encodeIfPresent(accountID, forKey: .accountID)
        try container.encodeIfPresent(width, forKey: .width)
        try container.encodeIfPresent(height, forKey: .height)
    }
    nonisolated init(id: Int, name: String, streamURL: String, icon: String?, categoryID: Int, originalName: String?, epgID: String? = nil, hasArchive: Bool = false, originalID: Int? = nil, accountID: UUID? = nil, width: Int? = nil, height: Int? = nil) {
        self.id = id; self.name = name; self.streamURL = streamURL; self.icon = icon; self.categoryID = categoryID; self.originalName = originalName; self.epgID = epgID; self.hasArchive = hasArchive
        self.originalID = originalID; self.accountID = accountID; self.width = width; self.height = height
        updateComputedProperties()
    }
    
    nonisolated init(id: Int, name: String, streamURL: String, icon: String?, categoryID: Int, originalName: String?, epgID: String?) {
        self.id = id; self.name = name; self.streamURL = streamURL; self.icon = icon; self.categoryID = categoryID; self.originalName = originalName; self.epgID = epgID; self.hasArchive = false
        updateComputedProperties()
    }
    
    nonisolated private mutating func updateComputedProperties() {
        let lower = name.lowercased()
        self.searchNormalizedName = lower
        self.qualityScore = StreamChannel.computeQualityScore(lowerName: lower)
    }
    
    nonisolated private static func computeQualityScore(lowerName: String) -> Int {
        var score = 0
        if lowerName.contains("4k") || lowerName.contains("uhd") || lowerName.contains("2160") { score += 100 }
        if lowerName.contains("fhd") || lowerName.contains("1080") { score += 80 }
        if lowerName.contains("720") || lowerName.contains("hd") || lowerName.contains("hevc") || lowerName.contains("h265") || lowerName.contains("h.265") || lowerName.contains("60fps") || lowerName.contains("hdr") { score += 50 }
        if lowerName.contains("usa") || lowerName.contains("(us)") || lowerName.contains("uk") || lowerName.contains("english") { score += 150 }
        let intTags = ["(es)", "(fr)", "(it)", "(pl)", "(ar)", "(pt)", "(ru)", "(nl)", "(tr)", "spanish", "french", "latino", "german", "italian", "portuguese", "arabic", "russian", "dutch", "turkish", "polish"]
        if intTags.contains(where: { lowerName.contains($0) }) { score -= 300 }
        return score
    }
}

nonisolated struct StreamCategory: Identifiable, Codable, Hashable, Equatable, Sendable {
    let id: Int; var name: String; var isHidden: Bool; var order: Int
    enum CodingKeys: String, CodingKey { case id = "category_id", name = "category_name" }
    
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeFlexibleID(forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.isHidden = false
        self.order = Int.max
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
    }
    nonisolated init(id: Int, name: String, isHidden: Bool = false, order: Int = 0) {
        self.id = id; self.name = name; self.isHidden = isHidden; self.order = order
    }
}

nonisolated struct SportConfig: Identifiable, Codable, Hashable, Sendable { var id: String; var name: String; var keywords: [String]; var order: Int }
