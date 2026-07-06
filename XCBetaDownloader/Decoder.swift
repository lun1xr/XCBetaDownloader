//
//  Decoder.swift
//  XCBetaDownloader
//
//  Created by Stephen Paul on 6/12/26.
//

import Foundation

struct XcodeRelease: Decodable, Identifiable {
    let id = UUID()
    let downloadURL: URL?
    let infoURL: URL?
    let releaseDate: ReleaseDate?
    let productName: String?
    let versionNumber: String?
    let betaNumber: Int?

    var versionName: String? {
        switch (productName, versionNumber, betaNumber) {
        case let (name?, version?, beta?):
            return "\(name) \(version) beta \(beta)"
        case let (name?, version?, nil):
            return "\(name) \(version)"
        case let (name?, nil, _):
            return name
        case let (nil, version?, beta?):
            return "\(version) beta \(beta)"
        case let (nil, version?, nil):
            return version
        default:
            return nil
        }
    }

    var isBeta: Bool {
        betaNumber != nil
    }

    enum RootKeys: String, CodingKey {
        case links
        case date
        case name
        case version
    }

    enum LinksKeys: String, CodingKey {
        case download
        case notes
    }

    enum URLKeys: String, CodingKey {
        case url
    }

    enum DateKeys: String, CodingKey {
        case day
        case month
        case year
    }

    enum VersionKeys: String, CodingKey {
        case number
        case release
    }

    enum ReleaseKeys: String, CodingKey {
        case beta
    }

    init(from decoder: Decoder) throws {
        //print("Starting XcodeReleaseSummary decode")

        let root = try decoder.container(keyedBy: RootKeys.self)
        //print("Root container found")

        productName = root.decodeLossy(String.self, forKey: .name, path: "name")
        //print("productName:", productName as Any)

        // MARK: - Date

        if let date = try? root.nestedContainer(keyedBy: DateKeys.self, forKey: .date) {
            //print("date container found")

            let day = date.decodeLossy(Int.self, forKey: .day, path: "date.day")
            let month = date.decodeLossy(Int.self, forKey: .month, path: "date.month")
            let year = date.decodeLossy(Int.self, forKey: .year, path: "date.year")

            //print("date.day:", day as Any)
            //print("date.month:", month as Any)
            //print("date.year:", year as Any)

            if let day, let month, let year {
                releaseDate = ReleaseDate(day: day, month: month, year: year)
                //print("releaseDate created:", releaseDate as Any)
            } else {
                releaseDate = nil
                //print("releaseDate nil because one or more date parts were missing")
            }
        } else {
            releaseDate = nil
            //print("date container missing or malformed")
        }

        // MARK: - Links

        if let links = try? root.nestedContainer(keyedBy: LinksKeys.self, forKey: .links) {
            //print("links container found")

            if let download = try? links.nestedContainer(keyedBy: URLKeys.self, forKey: .download) {
                //print("links.download container found")
                downloadURL = download.decodeLossy(URL.self, forKey: .url, path: "links.download.url")
                //print("downloadURL:", downloadURL as Any)
            } else {
                downloadURL = nil
                //print("links.download container missing or malformed")
            }

            if let notes = try? links.nestedContainer(keyedBy: URLKeys.self, forKey: .notes) {
                //print("links.notes container found")
                infoURL = notes.decodeLossy(URL.self, forKey: .url, path: "links.notes.url")
                //print("infoURL:", infoURL as Any)
            } else {
                infoURL = nil
                //print("links.notes container missing or malformed")
            }
        } else {
            downloadURL = nil
            infoURL = nil
            //print("links container missing or malformed")
        }

        // MARK: - Version

        if let version = try? root.nestedContainer(keyedBy: VersionKeys.self, forKey: .version) {
            //print("version container found")

            versionNumber = version.decodeLossy(String.self, forKey: .number, path: "version.number")
            //print("versionNumber:", versionNumber as Any)

            if let release = try? version.nestedContainer(keyedBy: ReleaseKeys.self, forKey: .release) {
                //print("version.release container found")

                betaNumber = release.decodeLossy(Int.self, forKey: .beta, path: "version.release.beta")
                //print("betaNumber:", betaNumber as Any)
            } else {
                betaNumber = nil
                //print("version.release container missing or malformed")
            }
        } else {
            versionNumber = nil
            betaNumber = nil
            //print("version container missing or malformed")
        }

        //print("Finished XcodeReleaseSummary decode")
        //print("Final versionName:", versionName as Any)
        //print("Final isBeta:", isBeta)
    }
}

struct ReleaseDate {
    let day: Int
    let month: Int
    let year: Int
}

extension KeyedDecodingContainer {
    func decodeLossy<T: Decodable>(
        _ type: T.Type,
        forKey key: Key,
        path: String
    ) -> T? {
        do {
            let value = try decodeIfPresent(type, forKey: key)

            if value == nil {
                //print("Missing or null:", path)
            } else {
                //print("Decoded:", path, "=", value as Any)
            }

            return value
        } catch {
            //print("Failed to decode:", path)
            //print("Error:", error)
            return nil
        }
    }
}
