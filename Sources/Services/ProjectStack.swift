import Foundation

/// The project's stack, detected on the device from its manifests (package.json, Package.swift, project.yml,
/// pyproject.toml, go.mod, Cargo.toml, pubspec.yaml…), so every agent knows what the project is built with even when a
/// request does not say it: skills are ranked against it, and skills.sh is searched for the stack's skills.
public enum ProjectStack {
    /// Files read at the project root and two folders down (monorepos: apps/web/package.json), at most 256 KB each.
    static let manifestNames: Set<String> = [
        "package.json", "tsconfig.json", "angular.json", "deno.json", "Package.swift", "project.yml", "Podfile",
        "requirements.txt", "requirements-dev.txt", "pyproject.toml", "Pipfile", "setup.py", "go.mod", "Cargo.toml",
        "Gemfile", "composer.json", "pubspec.yaml", "build.gradle", "build.gradle.kts", "settings.gradle",
        "settings.gradle.kts", "pom.xml", "CMakeLists.txt", "Makefile", "Dockerfile", "docker-compose.yml", "compose.yaml"
    ]
    static let skippedFolders: Set<String> = ["node_modules", ".git", "build", "dist", ".build", "Pods", "vendor", "venv",
                                              ".venv", "target", "DerivedData", "graphify-out", ".cityiscoding"]

    /// Detected technologies, frameworks before tools before languages, at most `limit`.
    public static func detect(root: URL, limit: Int = 8) -> [String] {
        let fm = FileManager.default
        var files: [String: String] = [:]
        var swiftSamples = 0
        func read(_ url: URL, as name: String) {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count < 256 * 1024 else { return }
            files[name] = String(decoding: data, as: UTF8.self)
        }
        func look(in folder: URL, prefix: String, depth: Int) {
            guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey],
                                                          options: [.skipsHiddenFiles]) else { return }
            for url in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = url.lastPathComponent
                let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                if name.hasSuffix(".xcodeproj") || name.hasSuffix(".csproj") || name.hasSuffix(".sln") {
                    files[prefix + name] = ""
                } else if isDirectory {
                    if depth < 2, !skippedFolders.contains(name) { look(in: url, prefix: prefix + name + "/", depth: depth + 1) }
                } else if manifestNames.contains(name) {
                    read(url, as: prefix + name)
                }
            }
        }
        look(in: root, prefix: "", depth: 0)
        // Swift: a few sources decide SwiftUI or UIKit.
        if files.keys.contains(where: { $0.hasSuffix("Package.swift") || $0.hasSuffix("project.yml") || $0.hasSuffix(".xcodeproj") }),
           let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            while let url = enumerator.nextObject() as? URL, swiftSamples < 40 {
                if skippedFolders.contains(url.lastPathComponent) { enumerator.skipDescendants(); continue }
                guard url.pathExtension == "swift", url.lastPathComponent != "Package.swift",
                      let handle = try? FileHandle(forReadingFrom: url) else { continue }
                files["sample/\(swiftSamples).swift"] = String(decoding: handle.readData(ofLength: 4096), as: UTF8.self)
                try? handle.close()
                swiftSamples += 1
            }
        }
        return detect(files: files, limit: limit)
    }

    /// `files`: relative path → text of the manifests (and sample sources) found. Pure, so CI checks it.
    public static func detect(files: [String: String], limit: Int = 8) -> [String] {
        // 0 framework, 1 tool or platform, 2 language.
        var found: [String: Int] = [:]
        func add(_ tag: String, _ rank: Int) { found[tag] = min(found[tag] ?? rank, rank) }
        for (path, text) in files {
            let name = (path as NSString).lastPathComponent
            let lower = text.lowercased()
            switch name {
            case "package.json":
                add("javascript", 2)
                let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
                var deps: Set<String> = []
                for key in ["dependencies", "devDependencies", "peerDependencies"] {
                    deps.formUnion(((object?[key] as? [String: Any]) ?? [:]).keys)
                }
                for (dep, tag, rank) in javascriptPackages where deps.contains(dep) { add(tag, rank) }
                if deps.contains(where: { $0.hasPrefix("@remix-run/") }) { add("remix", 0) }
            case "tsconfig.json": add("typescript", 2)
            case "angular.json": add("angular", 0)
            case "deno.json": add("deno", 1)
            case "Package.swift": add("swift", 2)
            case "project.yml":
                if lower.contains("targets:") { add("swift", 2); add("xcodegen", 1) }
                if lower.contains("platform: ios") || lower.contains("ios:") { add("ios", 1) }
            case "Podfile": add("ios", 1); add("cocoapods", 1)
            case "requirements.txt", "requirements-dev.txt", "pyproject.toml", "Pipfile", "setup.py":
                add("python", 2)
                for (word, tag) in pythonPackages where contains(lower, word) { add(tag, 0) }
            case "go.mod":
                add("golang", 2)
                for (module, tag) in [("gin-gonic/gin", "gin"), ("labstack/echo", "echo"), ("gofiber/fiber", "fiber")] where lower.contains(module) { add(tag, 0) }
            case "Cargo.toml":
                add("rust", 2)
                for (crate, tag) in [("tokio", "tokio"), ("axum", "axum"), ("actix-web", "actix"), ("bevy", "bevy"), ("tauri", "tauri")] where contains(lower, crate) { add(tag, 0) }
            case "Gemfile":
                add("ruby", 2)
                if contains(lower, "rails") { add("rails", 0) }
            case "composer.json":
                add("php", 2)
                if lower.contains("laravel/framework") { add("laravel", 0) }
                if lower.contains("symfony/") { add("symfony", 0) }
            case "pubspec.yaml":
                add("dart", 2)
                if lower.contains("flutter:") { add("flutter", 0) }
            case "build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts":
                if lower.contains("com.android") { add("android", 1) }
                if name.hasSuffix(".kts") || lower.contains("kotlin") { add("kotlin", 2) } else { add("java", 2) }
                if lower.contains("org.springframework.boot") { add("spring-boot", 0) }
            case "pom.xml":
                add("java", 2)
                if lower.contains("spring-boot") { add("spring-boot", 0) }
            case "CMakeLists.txt": add("cpp", 2); add("cmake", 1)
            case "Makefile":
                if text.contains("THEOS") { add("theos", 1); add("ios", 1) }
            case "Dockerfile", "docker-compose.yml", "compose.yaml": add("docker", 1)
            default:
                if name.hasSuffix(".xcodeproj") { add("swift", 2); add("ios", 1) }
                if name.hasSuffix(".csproj") || name.hasSuffix(".sln") { add("csharp", 2); add("dotnet", 1) }
                if name.hasSuffix(".swift") {
                    if text.contains("import SwiftUI") { add("swiftui", 0) }
                    if text.contains("import UIKit") { add("uikit", 0) }
                }
            }
        }
        if found["typescript"] != nil { found["javascript"] = nil }
        return found.sorted { $0.value != $1.value ? $0.value < $1.value : $0.key < $1.key }.prefix(limit).map { $0.key }
    }

    /// A whole word of a manifest ("flask" in "flask==3.0", not "flask" in "flasky").
    static func contains(_ text: String, _ word: String) -> Bool {
        var start = text.startIndex
        while let range = text.range(of: word, range: start..<text.endIndex) {
            let before = range.lowerBound == text.startIndex ? nil : text[text.index(before: range.lowerBound)]
            let after = range.upperBound == text.endIndex ? nil : text[range.upperBound]
            func boundary(_ c: Character?) -> Bool { c.map { !($0.isLetter || $0.isNumber || $0 == "_") } ?? true }
            if boundary(before), boundary(after) { return true }
            start = range.upperBound
        }
        return false
    }

    static let javascriptPackages: [(String, String, Int)] = [
        ("next", "nextjs", 0), ("nuxt", "nuxt", 0), ("@angular/core", "angular", 0), ("@sveltejs/kit", "svelte", 0),
        ("svelte", "svelte", 0), ("vue", "vue", 0), ("react-native", "react-native", 0), ("expo", "expo", 0),
        ("react", "react", 0), ("astro", "astro", 0), ("@nestjs/core", "nestjs", 0), ("express", "express", 0),
        ("hono", "hono", 0), ("electron", "electron", 0), ("three", "threejs", 0), ("tailwindcss", "tailwind", 1),
        ("@supabase/supabase-js", "supabase", 1), ("prisma", "prisma", 1), ("@prisma/client", "prisma", 1),
        ("drizzle-orm", "drizzle", 1), ("@playwright/test", "playwright", 1), ("vitest", "vitest", 1), ("jest", "jest", 1),
        ("typescript", "typescript", 2)
    ]
    static let pythonPackages: [(String, String)] = [
        ("django", "django"), ("fastapi", "fastapi"), ("flask", "flask"), ("pytest", "pytest"), ("torch", "pytorch"),
        ("tensorflow", "tensorflow"), ("langchain", "langchain"), ("streamlit", "streamlit"), ("pandas", "pandas")
    ]

    /// skills.sh queries for the technologies worth searching (a language alone, like "python" or "go", returns
    /// unrelated popular skills). Every word of the query must be in a suggested skill's name.
    public static let searchQueries: [String: String] = [
        "swiftui": "swiftui", "react": "react", "nextjs": "nextjs", "react-native": "react native", "expo": "expo",
        "vue": "vue", "nuxt": "nuxt", "svelte": "svelte", "angular": "angular", "tailwind": "tailwind",
        "fastapi": "fastapi", "django": "django", "flask": "flask", "golang": "golang", "rust": "rust", "flutter": "flutter",
        "laravel": "laravel", "rails": "rails", "supabase": "supabase", "prisma": "prisma", "playwright": "playwright",
        "kotlin": "kotlin", "spring-boot": "spring boot", "electron": "electron", "threejs": "threejs", "nestjs": "nestjs",
        "docker": "docker", "pytorch": "pytorch"
    ]

    /// Skills installed without asking (`autoInstall`): each from the technology's own organisation (Vercel for React),
    /// or the one this project's owner chose for SwiftUI. Checked on skills.sh on 2026-12-03 (installs then).
    public static let curated: [String: String] = [
        "react": "vercel-labs/agent-skills@vercel-react-best-practices",          // 955K
        "nextjs": "vercel-labs/agent-skills@vercel-react-best-practices",
        "react-native": "vercel-labs/agent-skills@vercel-react-native-skills",    // 299K
        "svelte": "sveltejs/ai-tools@svelte-core-bestpractices",                  // 13K
        "fastapi": "fastapi/fastapi@fastapi",                                     // 17K
        "flutter": "flutter/agent-plugins@flutter-apply-architecture-best-practices", // 49K
        "supabase": "supabase/agent-skills@supabase",                             // 381K
        "swiftui": "twostraws/swiftui-agent-skill@swiftui-pro"                    // 40K
    ]
}
