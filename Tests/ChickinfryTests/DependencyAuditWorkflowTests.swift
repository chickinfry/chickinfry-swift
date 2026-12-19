import Foundation
import Testing

@Suite struct DependencyAuditWorkflowTests {
    @Test func sbomJobOmitsArtifactUploadAndPreservesReleaseAttachment() throws {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) {
            let parent = dir.deletingLastPathComponent()
            if parent == dir { break }
            dir = parent
        }
        let workflowURL = dir.appendingPathComponent(".github/workflows/dependency-audit.yml")
        guard FileManager.default.fileExists(atPath: workflowURL.path) else {
            return
        }
        let content = try String(contentsOf: workflowURL, encoding: .utf8)
        let sbomRange = try #require(content.range(of: "\n  sbom:\n"))
        let sbomJob = String(content[sbomRange.lowerBound...])

        #expect(!content.contains("actions/upload-artifact@"))
        #expect(!content.contains("workflow artifact"))
        #expect(!content.contains("gh release create"))
        #expect(sbomJob.contains("if: github.event_name == 'push' && startsWith(github.ref, 'refs/tags/v')"))
        #expect(sbomJob.contains("permissions:\n      contents: write"))
        #expect(sbomJob.contains(#"gh release upload "$GITHUB_REF_NAME" "sbom/$GITHUB_REF_NAME.spdx.json" --clobber"#))
    }
}
