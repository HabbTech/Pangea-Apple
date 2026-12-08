import SwiftData
import MeshtasticProtobufs

extension StoreForwardConfigEntity {
	convenience init(config: ModuleConfig.StoreForwardConfig) {
		self.init()
		self.enabled = config.enabled
		self.heartbeat = config.heartbeat
		self.records = Int32(truncatingIfNeeded: config.records)
		self.historyReturnMax = Int32(truncatingIfNeeded: config.historyReturnMax)
		self.historyReturnWindow = Int32(truncatingIfNeeded: config.historyReturnWindow)
	}

	func update(with config: ModuleConfig.StoreForwardConfig) {
		enabled = config.enabled
		heartbeat = config.heartbeat
		records = Int32(truncatingIfNeeded: config.records)
		historyReturnMax = Int32(truncatingIfNeeded: config.historyReturnMax)
		historyReturnWindow = Int32(truncatingIfNeeded: config.historyReturnWindow)
	}
}
