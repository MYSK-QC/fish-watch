import CoreTransferable
import Foundation
import UniformTypeIdentifiers

struct PhotoPickerPayload: Transferable, Sendable {
    let jpeg: Data

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { file in
            // The picker grants temporary access only to this selected photo.
            // Prepare it while the file is accessible; never keep the original.
            PhotoPickerPayload(jpeg: try PhotoPreparation.prepare(file: file.file))
        }
    }
}
