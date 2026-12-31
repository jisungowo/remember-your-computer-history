enum DomainWords {
        static func `empty`(english: Bool) -> String { english ? "Enter a domain, like example.com." : "请填写域名，例如 example.com。" }
        static func `invalid`(english: Bool) -> String { english ? "Enter just the domain, like example.com. Leave out https://, paths, and wildcards." : "请只填域名，如 example.com，不含协议、路径或通配符。" }
        static func `tooLong`(english: Bool) -> String { english ? "The list can’t exceed 4,096 bytes." : "这份名单不能超过 4096 字节。" }
}
