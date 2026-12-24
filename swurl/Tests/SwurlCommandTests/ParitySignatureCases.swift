/// `--aws-sigv4`: with the date given, both programs' signatures are the same, or one of them signs something else.
extension Parity {
    /// Through a proxy, so that the host's name, which is signed, is the same for both.
    private static func signed(_ name: String, _ options: String, _ url: String = "http://svc.reg.test/", scope: String = "aws:amz", files: [String: [UInt8]] = [:]) -> Parity {
        Parity("--aws-sigv4, \(name)", "-sS -x {0} -u key:secret --aws-sigv4 '\(scope)' \(options) '\(url)'", files: files)
    }

    private static let date = "-H 'X-Amz-Date: 20260102T030405Z'"

    static let signatures: [Parity] = [
        signed("GET", date),
        signed("Date", "-H 'Date: 20260102T030405Z'"),
        signed("a date that isn't one", "-H 'Date: yesterday'"),
        signed("HEAD", "-I \(date)"),
        signed("POST", "-d a=b \(date)"),
        signed("-X", "-X DELETE \(date)"),
        signed("-T", "-T f \(date)", files: ["f": bytes("text")]),
        signed("a form", "-F a=b -H 'X-Amz-Content-Sha256: y' \(date)"),
        signed("a query", date, "http://svc.reg.test/?b=2&a=1&c&a=%41+%2b%2F&e=*&&z=~"),
        signed("a path", date, "http://svc.reg.test/a%20b/c+d/~e/%zz/f*"),
        // (Not through a proxy, which curl gives the URL as it was written.)
        Parity("--aws-sigv4, a path sent another way", "-sS --connect-to ::{0} -u key:secret --aws-sigv4 aws:amz \(date) 'http://svc.reg.test/a%2fb/é/../c?x=%2f&é'"),
        Parity("--aws-sigv4, S3, a path sent another way", "-sS --connect-to ::{0} -u key:secret --aws-sigv4 aws:amz \(date) http://s3.reg.test/a%2fb/é"),
        signed("a port", date, "http://svc.reg.test:81/"),
        signed("headers", "\(date) -H 'B:  two   words ' -H 'a: 1' -H 'X;' -H 'Gone:' -H 'A: 2' -H 'a-b: 3'"),
        signed("Host", "\(date) -H 'Host: other'"),
        signed("no Host", "\(date) -H Host:"),
        signed("the user's Authorization", "\(date) -H 'Authorization: x'"),
        signed("a region and a service", date, "http://h.test/", scope: "aws:amz:us-east-2:es"),
        signed("a region", date, scope: "aws:amz:us-east-2"),
        signed("one provider", "-H 'X-Goog-Date: 20260102T030405Z'", scope: "goog"),
        signed("another's headers", "-H 'X-Osc-Date: 20260102T030405Z'", scope: "osc:OSC"),
        signed("nothing", date, scope: ""),
        signed("no provider", date, scope: ":amz"),
        signed("a gap", "-H 'X-Aws-Date: 20260102T030405Z'", scope: "aws::reg:svc"),
        signed("a name without a service", date, "http://localhost/"),
        signed("a name without a region", date, "http://svc.test/"),
        signed("S3", date, "http://s3.reg.test/a%20b/c=d"),
        signed("S3, -d", "\(date) -d abc", "http://s3.reg.test/a"),
        signed("S3, -T", "\(date) -T f", "http://s3.reg.test/a", files: ["f": bytes("text")]),
        signed("S3, -T of nothing", "\(date) -T f", "http://s3.reg.test/a", files: ["f": []]),
        signed("S3, a hash", "\(date) -H 'x-amz-content-sha256:  UNSIGNED-PAYLOAD '", "http://s3.reg.test/a"),
        signed("S3 of others", date, "http://h.test/%41", scope: "aws:amz:r:s3express"),
        signed("--path-as-is", "--path-as-is \(date)"),
        signed("--compressed and cookies", "--compressed -b a=b \(date)"),
        Parity("--aws-sigv4, no user", "-sS -x {0} --aws-sigv4 aws:amz http://svc.reg.test/"),
        Parity("--aws-sigv4, a user with odd characters", "-sS -x {0} -u 'a/b c:p' --aws-sigv4 aws:amz \(date) http://svc.reg.test/"),
        Parity("--aws-sigv4, refused", "-sS -x {0} -u a:b --aws-sigv4 aws:amz \(date) http://svc.reg.test/", [answer(http("403 No"), http())]),
        Parity("--aws-sigv4, redirected", "-sSL -x {0} -u a:b --aws-sigv4 aws:amz \(date) http://svc.reg.test/",
               [answer(http("302 Found", "Location: /x"), http("302 Found", "Location: http://other.reg.test/"), http())]),
        Parity("--aws-sigv4 and --basic", "-sS -x {0} -u a:b --basic --aws-sigv4 aws:amz \(date) http://svc.reg.test/"),
    ]
}
