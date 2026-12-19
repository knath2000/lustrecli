import LustreCore
import XCTest

final class StaticProviderResolverTests: XCTestCase {
    func testDirectHLSPlaylistResolvesAsHLSQuality() async throws {
        let playlistURL = URL(string: "https://s10-s501740.97bf1.com/hls/bKgOttQk34jq4PQ3z1M23Mrx5BAXNZrV/index_1280x720.m3u8")!
        let resolver = StaticProviderResolver(
            fetch: { _, _ in
                XCTFail("Direct media URLs must not fetch a page.")
                throw ProviderResolverError.network("unexpected fetch")
            },
            randomSuffix: { "unused" },
            nowMilliseconds: { "0" }
        )

        let resolution = try await resolver.resolve(url: playlistURL)

        XCTAssertEqual(resolution.provider, .direct)
        XCTAssertEqual(resolution.qualities.map(\.label), ["stream"])
        XCTAssertEqual(resolution.qualities.map(\.mediaKind), [.hls])
        XCTAssertEqual(resolution.qualities.first?.url, playlistURL)
    }

    func testResolvesPMVHavenTargetMediaAndExcludesRecommendationPreviews() async throws {
        let pageURL = URL(string: "https://pmvhaven.com/video/finisher-deluxe_677a811ae84743c58890e792")!
        let resolver = StaticProviderResolver(
            fetch: { url, headers in
                XCTAssertEqual(url, pageURL)
                XCTAssertEqual(headers["User-Agent"], NetworkConstants.chromeUserAgent)
                return HTTPPage(
                    body: #"""
                    <html><head>
                    <meta property="og:title" content="Finisher Deluxe by FallenOne - PMVHaven">
                    <meta property="og:image" content="https://pmvhavencloud.example/target/thumbnail.png">
                    </head><body><script>
                    "https:\u002F\u002Fpmvhavencloud.example\u002Ftarget\u002FFinisher_Deluxe.mp4"
                    "https:\u002F\u002Fpmvhavencloud.example\u002Ftarget\u002FvideoPreview\u002Fpreview.mp4"
                    "https:\u002F\u002Fpmvhavencloud.example\u002Ftarget\u002F1080p.m3u8"
                    "https:\u002F\u002Fpmvhavencloud.example\u002Ftarget\u002F720p.m3u8"
                    "https:\u002F\u002Fpmvhavencloud.example\u002Ftarget\u002Fmaster.m3u8"
                    "https:\u002F\u002Fpmvhavencloud.example\u002Frecommendation\u002FvideoPreview\u002Fother.mp4"
                    </script></body></html>
                    """#,
                    finalURL: url,
                    statusCode: 200
                )
            },
            randomSuffix: { "unused" },
            nowMilliseconds: { "0" }
        )

        let resolution = try await resolver.resolve(url: pageURL)

        XCTAssertEqual(resolution.provider, .pmvHaven)
        XCTAssertEqual(resolution.title, "Finisher Deluxe by FallenOne")
        XCTAssertEqual(resolution.thumbnailURL?.absoluteString, "https://pmvhavencloud.example/target/thumbnail.png")
        XCTAssertEqual(resolution.qualities.map(\.label), ["MP4", "1080p", "720p", "Master HLS"])
        XCTAssertEqual(resolution.qualities.map(\.mediaKind), [.direct, .hls, .hls, .hls])
        XCTAssertTrue(resolution.qualities.allSatisfy {
            $0.headers["Referer"] == "https://pmvhaven.com/"
                && $0.headers["User-Agent"] == NetworkConstants.chromeUserAgent
                && !$0.url.path.contains("videoPreview")
        })
    }

    func testRejectsPMVHavenLookalikeHostWithoutFetchingIt() async throws {
        let resolver = StaticProviderResolver(
            fetch: { url, _ in
                XCTFail("Lookalike PMVHaven host must not be fetched.")
                return HTTPPage(body: "", finalURL: url, statusCode: 200)
            },
            randomSuffix: { "unused" },
            nowMilliseconds: { "0" }
        )

        do {
            _ = try await resolver.resolve(url: URL(string: "https://pmvhaven.com.attacker.example/video/test")!)
            XCTFail("Expected a lookalike host to remain unsupported.")
        } catch ProviderResolverError.unsupportedProvider {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testResolvesExactLiveMyDaddyEscapedSourceShape() async throws {
        let embedURL = URL(string: "https://mydaddy.cc/video/3f5db4343ed074bcca/")!
        let resolver = StaticProviderResolver(
            fetch: { url, headers in
                XCTAssertEqual(url, embedURL)
                XCTAssertEqual(headers["Referer"], "https://hqporner.com/")
                XCTAssertEqual(headers["User-Agent"], NetworkConstants.chromeUserAgent)
                return HTTPPage(
                    body: #"""
                    <video>
                      <source src=\"//s24.bigcdn.cc/pubs/6a61af23e66242.19596701/360.mp4\" title=\"360p\" type=\"video/mp4\" />
                      <source src=\"//s24.bigcdn.cc/pubs/6a61af23e66242.19596701/720.mp4\" title=\"720p HD\" type=\"video/mp4\" />
                      <source src=\"//s24.bigcdn.cc/pubs/6a61af23e66242.19596701/360.mp4\" title=\"360p\" type=\"video/mp4\" />
                      <source src=\"//s24.bigcdn.cc/pubs/6a61af23e66242.19596701/1080.mp4\" title=\"1080p Full HD\" type=\"video/mp4\" />
                    </video>
                    """#,
                    finalURL: url,
                    statusCode: 200
                )
            },
            randomSuffix: { "unused" },
            nowMilliseconds: { "0" }
        )

        let resolution = try await resolver.resolve(url: embedURL)

        XCTAssertEqual(resolution.qualities.map(\.label), ["1080p Full HD", "720p HD", "360p"])
        XCTAssertEqual(resolution.qualities.map(\.url.absoluteString), [
            "https://s24.bigcdn.cc/pubs/6a61af23e66242.19596701/1080.mp4",
            "https://s24.bigcdn.cc/pubs/6a61af23e66242.19596701/720.mp4",
            "https://s24.bigcdn.cc/pubs/6a61af23e66242.19596701/360.mp4"
        ])
        XCTAssertTrue(resolution.qualities.allSatisfy {
            $0.headers["Referer"] == embedURL.absoluteString
                && $0.headers["User-Agent"] == NetworkConstants.chromeUserAgent
        })
    }

    func testResolvesMyDaddySourceTagsWithDeterministicQualitiesAndHeaders() async throws {
        let embedURL = URL(string: "https://embed.mydaddy.cc/video/working")!
        let resolver = StaticProviderResolver(
            fetch: { url, headers in
                XCTAssertEqual(url, embedURL)
                XCTAssertEqual(headers["User-Agent"], NetworkConstants.chromeUserAgent)
                XCTAssertEqual(headers["Referer"], "https://hqporner.com/")
                return HTTPPage(
                    body: #"""
                    <html><head><title>Fixture video</title></head><body><video>
                      <source src="//cdn.example.com/video-720.mp4" title="720p">
                      <source label="1080p" src="/media/video-1080.mp4">
                      <source src="https://cdn.example.com/video-720.mp4" label="720p duplicate">
                      <source src="https://cdn.example.com/player.js" label="2160p">
                      <source src="https://cdn.example.com/poster.jpg" label="480p">
                      <source src="https://cdn.example.com/watch" label="360p">
                    </video></body></html>
                    """#,
                    finalURL: url,
                    statusCode: 200
                )
            },
            randomSuffix: { "unused" },
            nowMilliseconds: { "0" }
        )

        let resolution = try await resolver.resolve(url: embedURL)

        XCTAssertEqual(resolution.sourcePageURL, embedURL)
        XCTAssertEqual(resolution.provider, .myDaddy)
        XCTAssertEqual(resolution.title, "Fixture video")
        XCTAssertEqual(resolution.qualities.map(\.label), ["1080p", "720p"])
        XCTAssertEqual(resolution.qualities.map(\.url.absoluteString), [
            "https://embed.mydaddy.cc/media/video-1080.mp4",
            "https://cdn.example.com/video-720.mp4"
        ])
        XCTAssertTrue(resolution.qualities.allSatisfy {
            $0.headers["Referer"] == embedURL.absoluteString
                && $0.headers["User-Agent"] == NetworkConstants.chromeUserAgent
                && $0.resolutionMethod == "Static mydaddy source resolver"
        })
        XCTAssertTrue(resolution.trace.contains { $0.contains("2 unique media") })
    }

    func testMyDaddyBlockedPageReturnsNoMediaFound() async throws {
        let resolver = StaticProviderResolver(
            fetch: { url, _ in
                HTTPPage(
                    body: "<html><body>This domain has been blocked.</body></html>",
                    finalURL: url,
                    statusCode: 200
                )
            },
            randomSuffix: { "unused" },
            nowMilliseconds: { "0" }
        )

        do {
            _ = try await resolver.resolve(url: URL(string: "https://mydaddy.cc/video/3f5db4343ed074bcca/")!)
            XCTFail("Expected a blocked page with no source tags to return noMediaFound.")
        } catch ProviderResolverError.noMediaFound {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testDoesNotTrustMyDaddyLookalikeHost() async throws {
        let resolver = StaticProviderResolver(
            fetch: { url, _ in
                XCTFail("Lookalike host must not be fetched.")
                return HTTPPage(body: "", finalURL: url, statusCode: 200)
            },
            randomSuffix: { "unused" },
            nowMilliseconds: { "0" }
        )

        do {
            _ = try await resolver.resolve(url: URL(string: "https://mydaddy.cc.attacker.example/video/abc")!)
            XCTFail("Expected the lookalike host to remain unsupported.")
        } catch ProviderResolverError.unsupportedProvider {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testResolvesPlaymogoPassURLWithRequiredHeaders() async throws {
        let resolver = StaticProviderResolver(
            fetch: { url, headers in
                if url.path.contains("pass_md5") {
                    XCTAssertEqual(headers["Referer"], "https://playmogo.com/e/abc")
                    return HTTPPage(body: "https://edge.cloudatacdn.com/media/~", finalURL: url, statusCode: 200)
                }
                return HTTPPage(
                    body: #"<title>Example</title><script>$.get('/pass_md5/abc', function(a) { return a + '?token=token-value&expiry=' + Date.now() })</script>"#,
                    finalURL: URL(string: "https://playmogo.com/e/abc")!,
                    statusCode: 200
                )
            },
            randomSuffix: { "abcdefghij" },
            nowMilliseconds: { "1700000000000" }
        )

        let resolution = try await resolver.resolve(url: URL(string: "https://vide0.net/e/abc")!)

        XCTAssertEqual(resolution.provider, .doodStream)
        XCTAssertEqual(resolution.title, "Example")
        XCTAssertEqual(resolution.qualities.first?.url.absoluteString, "https://edge.cloudatacdn.com/media/~abcdefghij?token=token-value&expiry=1700000000000")
        XCTAssertEqual(resolution.qualities.first?.headers["Referer"], "https://playmogo.com/e/abc")
        XCTAssertEqual(resolution.qualities.first?.resolutionMethod, "Static Playmogo resolver")
    }

    func testResolvesMixDropStaticMediaConfiguration() async throws {
        let resolver = StaticProviderResolver(
            fetch: { url, _ in
                HTTPPage(
                    body: #"<title>Mix</title><script>MDCore.wurl = "https://cdn.mxcontent.net/video.mp4"</script>"#,
                    finalURL: url,
                    statusCode: 200
                )
            },
            randomSuffix: { "unused" },
            nowMilliseconds: { "0" }
        )

        let resolution = try await resolver.resolve(url: URL(string: "https://mixdrop.co/e/xyz")!)

        XCTAssertEqual(resolution.provider, .mixDrop)
        XCTAssertEqual(resolution.qualities.first?.url.absoluteString, "https://cdn.mxcontent.net/video.mp4")
        XCTAssertEqual(resolution.qualities.first?.headers["Referer"], "https://mixdrop.co/e/xyz")
    }

    func testResolvesMixDropMediaFromPackedJavaScript() async throws {
        let resolver = StaticProviderResolver(
            fetch: { url, _ in
                HTTPPage(
                    body: #"""
                    <script>eval(function(p,a,c,k,e,d){e=function(c){return c};if(!''.replace(/^/,String)){while(c--){d[c]=k[c]||c}k=[function(e){return d[e]}];e=function(){return'\\w+'};c=1};while(c--){if(k[c]){p=p.replace(new RegExp('\\b'+e(c)+'\\b','g'),k[c])}}return p}('0.1="//2.3.4/5/6.7?8=9&10=11&12=13";0.14="badfile.mp4";',10,15,'MDCore|wurl|q2dgt5pce|mxcontent|net|v2|039jlq83he41d6|mp4|s|sig|e|9999999999|_t|8888888888|vfile'.split('|'),0,{}))</script>
                    """#,
                    finalURL: url,
                    statusCode: 200
                )
            },
            randomSuffix: { "unused" },
            nowMilliseconds: { "0" }
        )

        let resolution = try await resolver.resolve(url: URL(string: "https://mixdrop.co/e/packed")!)

        XCTAssertEqual(resolution.qualities.first?.url.absoluteString, "https://q2dgt5pce.mxcontent.net/v2/039jlq83he41d6.mp4?s=sig&e=9999999999&_t=8888888888")
        XCTAssertEqual(resolution.qualities.first?.resolutionMethod, "Static MixDrop resolver")
    }

    func testFallsBackToCurrentMixDropMirrorAndAcceptsExtensionlessMediaURL() async throws {
        let requestedURL = URL(string: "https://mxdrop.to/e/abc123")!
        let mirrorURL = URL(string: "https://miiiixdrop.net/f/abc123")!
        let mediaURL = "https://edge.mxcontent.net/d/abc123/signed-delivery-token"
        let resolver = StaticProviderResolver(
            fetch: { url, _ in
                if url == requestedURL {
                    return HTTPPage(body: "<title>Unavailable mirror</title>", finalURL: url, statusCode: 200)
                }
                XCTAssertEqual(url, mirrorURL)
                return HTTPPage(
                    body: #"<script>MDCore.wurl = "\#(mediaURL)"</script>"#,
                    finalURL: url,
                    statusCode: 200
                )
            },
            randomSuffix: { "unused" },
            nowMilliseconds: { "0" }
        )

        let resolution = try await resolver.resolve(url: requestedURL)

        XCTAssertEqual(resolution.qualities.first?.url.absoluteString, mediaURL)
        XCTAssertEqual(resolution.qualities.first?.headers["Referer"], mirrorURL.absoluteString)
        XCTAssertTrue(resolution.trace.contains { $0.contains("fallback mirror") })
    }

    func testDoesNotFetchMixDropMirrorWhenInitialPageResolves() async throws {
        let requestedURL = URL(string: "https://mixdrop.co/e/abc123")!
        let resolver = StaticProviderResolver(
            fetch: { url, _ in
                XCTAssertEqual(url, requestedURL, "A working provider page should not trigger a mirror fetch.")
                return HTTPPage(
                    body: #"<script>MDCore.wurl = "https://edge.mxcontent.net/v2/abc123.mp4"</script>"#,
                    finalURL: url,
                    statusCode: 200
                )
            },
            randomSuffix: { "unused" },
            nowMilliseconds: { "0" }
        )

        let resolution = try await resolver.resolve(url: requestedURL)

        XCTAssertEqual(resolution.qualities.first?.url.absoluteString, "https://edge.mxcontent.net/v2/abc123.mp4")
        XCTAssertFalse(resolution.trace.contains { $0.contains("fallback mirror") })
    }

    func testRejectsPrivateAddressLiterals() {
        let blocked = [
            "http://0.0.0.0/",
            "http://[0:0:0:0:0:0:0:1]/",
            "http://[fd12:3456::1]/",
            "http://[fe80::1]/"
        ]

        for value in blocked {
            XCTAssertFalse(URLSafetyPolicy.isAllowed(URL(string: value)!), "\(value) must not be fetched by the agent.")
        }
    }

    func testRejectsUnsafeRedirectFinalURLFromProviderFetch() async throws {
        let resolver = StaticProviderResolver(
            fetch: { _, _ in
                HTTPPage(
                    body: #"<script>MDCore.wurl = "https://cdn.mxcontent.net/video.mp4"</script>"#,
                    finalURL: URL(string: "http://[fd00::1]/internal")!,
                    statusCode: 200
                )
            },
            randomSuffix: { "unused" },
            nowMilliseconds: { "0" }
        )

        do {
            _ = try await resolver.resolve(url: URL(string: "https://mixdrop.co/e/redirect")!)
            XCTFail("Expected an unsafe redirect destination to be rejected.")
        } catch ProviderResolverError.invalidURL {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testRejectsNonMediaMixDropCDNAsset() async throws {
        let resolver = StaticProviderResolver(
            fetch: { url, _ in
                HTTPPage(
                    body: #"<script>MDCore.wurl = "https://edge.mxcontent.net/assets/player.js"</script>"#,
                    finalURL: url,
                    statusCode: 200
                )
            },
            randomSuffix: { "unused" },
            nowMilliseconds: { "0" }
        )

        do {
            _ = try await resolver.resolve(url: URL(string: "https://mixdrop.co/e/abc123")!)
            XCTFail("Expected a non-media CDN asset to be rejected.")
        } catch ProviderResolverError.noMediaFound {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testClassifiesCloudflareChallengeForVerificationBridge() async throws {
        let resolver = StaticProviderResolver(
            fetch: { url, _ in HTTPPage(body: "<html>cf-mitigated: challenge</html>", finalURL: url, statusCode: 403) },
            randomSuffix: { "unused" },
            nowMilliseconds: { "0" }
        )

        do {
            _ = try await resolver.resolve(url: URL(string: "https://playmogo.com/e/abc")!)
            XCTFail("Expected a Cloudflare verification result")
        } catch ProviderResolverError.cloudflareChallenge {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testResolvesStreamTapeStaticMediaConfiguration() async throws {
        let embedURL = URL(string: "https://streamtape.com/e/xyz")!
        let mediaURL = URL(string: "https://delivery.tapecontent.net/radosgw/abc/video.mp4")!
        let resolver = StaticProviderResolver(
            requestFetch: { request in
                if request.url == embedURL {
                    return HTTPPage(
                        body: #"<title>Tape</title><script>sources:[{file: "https://streamta.pe/get_video?id=abc"}]</script>"#,
                        finalURL: request.url,
                        statusCode: 200
                    )
                }
                XCTAssertEqual(request.method, "HEAD")
                XCTAssertEqual(request.url.absoluteString, "https://streamta.pe/get_video?id=abc&stream=1")
                return HTTPPage(body: "", finalURL: mediaURL, statusCode: 200)
            }
        )

        let resolution = try await resolver.resolve(url: embedURL)

        XCTAssertEqual(resolution.provider, .streamTape)
        XCTAssertEqual(resolution.qualities.first?.url, mediaURL)
        XCTAssertEqual(resolution.qualities.first?.resolutionMethod, "Static StreamTape resolver")
    }

    func testStreamTapeCurrentAssignmentWinsOverDecoyHiddenTokens() async throws {
        let embedURL = URL(string: "https://streamtape.com/e/abc")!
        let mediaURL = URL(string: "https://delivery.tapecontent.net/radosgw/abc/video.mp4")!
        let resolver = StaticProviderResolver(
            requestFetch: { request in
                if request.url == embedURL {
                    return HTTPPage(
                        body: #"""
                        <div id="ideoolink">/streamtape.com/get_video?id=abc&token=decoy-one</div>
                        <span id="botlink">/streamtape.com/get_video?id=abc&token=decoy-two</span>
                        <script>
                        document.getElementById('ideoolink').innerHTML = "/streamtape.c" + ''+ ('xcdbom/get_video?id=abc&token=current').substring(1).substring(2);
                        document.getElementById('botlink').innerHTML = '//streamtape.'+ ('xyzacom/get_video?id=abc&token=current').substring(4);
                        document.getElementById('robotlink').innerHTML = '//streamtape.'+ ('xcdcom/get_video?id=abc&token=current').substring(2).substring(1);
                        </script>
                        """#,
                        finalURL: request.url,
                        statusCode: 200
                    )
                }
                XCTAssertEqual(request.method, "HEAD")
                XCTAssertEqual(request.url.absoluteString, "https://streamtape.com/get_video?id=abc&token=current&stream=1")
                XCTAssertEqual(request.headers["Referer"], embedURL.absoluteString)
                XCTAssertEqual(request.headers["User-Agent"], NetworkConstants.chromeUserAgent)
                return HTTPPage(body: "", finalURL: mediaURL, statusCode: 200)
            }
        )

        let resolution = try await resolver.resolve(url: embedURL)

        XCTAssertEqual(resolution.qualities.first?.url, mediaURL)
        XCTAssertEqual(resolution.qualities.first?.headers["Referer"], embedURL.absoluteString)
    }

    func testStreamTapeFallsBackToOneByteRangeWhenHeadFails() async throws {
        let embedURL = URL(string: "https://streamtape.com/e/abc")!
        let mediaURL = URL(string: "https://delivery.tapecontent.net/radosgw/abc/video.mp4")!
        let resolver = StaticProviderResolver(
            requestFetch: { request in
                if request.url == embedURL {
                    return HTTPPage(
                        body: #"<span id="captchalink">/get_video?id=abc&token=current</span>"#,
                        finalURL: request.url,
                        statusCode: 200
                    )
                }
                XCTAssertEqual(request.headers["Referer"], embedURL.absoluteString)
                XCTAssertEqual(request.headers["User-Agent"], NetworkConstants.chromeUserAgent)
                if request.method == "HEAD" {
                    return HTTPPage(body: "", finalURL: request.url, statusCode: 405)
                }
                XCTAssertEqual(request.method, "GET")
                XCTAssertEqual(request.headers["Range"], "bytes=0-0")
                return HTTPPage(body: "", finalURL: mediaURL, statusCode: 206)
            }
        )

        let resolution = try await resolver.resolve(url: embedURL)

        XCTAssertEqual(resolution.qualities.first?.url, mediaURL)
    }

    func testStreamTapeRejectsNonIntegerExpressionAndMaliciousHiddenHost() async throws {
        let embedURL = URL(string: "https://streamtape.com/e/abc")!
        let resolver = StaticProviderResolver(
            requestFetch: { request in
                XCTAssertEqual(request.url, embedURL)
                return HTTPPage(
                    body: #"""
                    <div id="botlink">https://evil.example/get_video?id=abc</div>
                    <script>
                    document.getElementById('botlink').innerHTML = '//streamtape.' + ('xyzacom/get_video?id=abc').substring(window.start);
                    </script>
                    """#,
                    finalURL: request.url,
                    statusCode: 200
                )
            }
        )

        do {
            _ = try await resolver.resolve(url: embedURL)
            XCTFail("Expected malformed expression rejection")
        } catch let error as ProviderResolverError {
            XCTAssertTrue(error.localizedDescription.contains("malformed"))
        }
    }

    func testStreamTapeRejectsUnrelatedRedirectHost() async throws {
        let embedURL = URL(string: "https://streamtape.com/e/abc")!
        let resolver = StaticProviderResolver(
            requestFetch: { request in
                if request.url == embedURL {
                    return HTTPPage(
                        body: #"<span id="captchalink">/get_video?id=abc&token=current</span>"#,
                        finalURL: request.url,
                        statusCode: 200
                    )
                }
                return HTTPPage(
                    body: "",
                    finalURL: URL(string: "https://media.example/video.mp4")!,
                    statusCode: 200
                )
            }
        )

        do {
            _ = try await resolver.resolve(url: embedURL)
            XCTFail("Expected unrelated redirect rejection")
        } catch let error as ProviderResolverError {
            XCTAssertTrue(error.localizedDescription.contains("rejected host"))
        }
    }

    func testStreamTapeRejectsPrivateNetworkRedirect() async throws {
        let embedURL = URL(string: "https://streamtape.com/e/abc")!
        let resolver = StaticProviderResolver(
            requestFetch: { request in
                if request.url == embedURL {
                    return HTTPPage(
                        body: #"<span id="captchalink">/get_video?id=abc&token=current</span>"#,
                        finalURL: request.url,
                        statusCode: 200
                    )
                }
                return HTTPPage(
                    body: "",
                    finalURL: URL(string: "https://127.0.0.1/video.mp4")!,
                    statusCode: 200
                )
            }
        )

        do {
            _ = try await resolver.resolve(url: embedURL)
            XCTFail("Expected private redirect rejection")
        } catch let error as ProviderResolverError {
            XCTAssertTrue(error.localizedDescription.contains("redirect failed"))
        }
    }

    func testStreamTapeRejectsHTMLTokenResponseWithoutRedirect() async throws {
        let embedURL = URL(string: "https://streamtape.com/e/abc")!
        let resolver = StaticProviderResolver(
            requestFetch: { request in
                if request.url == embedURL {
                    return HTTPPage(
                        body: #"<span id="captchalink">/get_video?id=abc&token=expired</span>"#,
                        finalURL: request.url,
                        statusCode: 200
                    )
                }
                return HTTPPage(body: "<html>invalid token</html>", finalURL: request.url, statusCode: 200)
            }
        )

        do {
            _ = try await resolver.resolve(url: embedURL)
            XCTFail("Expected invalid token response rejection")
        } catch let error as ProviderResolverError {
            XCTAssertTrue(error.localizedDescription.contains("did not redirect"))
        }
    }
}
