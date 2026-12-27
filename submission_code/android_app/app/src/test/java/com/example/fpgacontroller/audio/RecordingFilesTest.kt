package com.example.fpgacontroller.audio

import java.io.File
import java.io.IOException
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class RecordingFilesTest {
    @get:Rule val temporary = TemporaryFolder()

    @Test fun deletesOnlyTheSelectedRecordingAndItsRecoveryFiles() {
        val root = temporary.newFolder("recordings")
        val selected = listOf("take.wav", "take.pcm.part", "take.wav.tmp", "take.meta.json",
            "take.meta.json.bak", "take.meta.json.new").map { File(root, it).apply { writeText("audio") } }
        val neighbor = File(root, "take2.wav").apply { writeText("keep") }
        val unrelated = File(root, "notes.txt").apply { writeText("keep") }
        deleteRecordingFiles(root, "take")
        assertTrue(selected.none(File::exists))
        assertTrue(neighbor.readText() == "keep")
        assertTrue(unrelated.readText() == "keep")
        // Repeated deletion must not touch other files.
        deleteRecordingFiles(root, "take")
        assertTrue(neighbor.exists())
    }

    @Test fun refusesPathTraversalWithoutTouchingFiles() {
        val root = temporary.newFolder("recordings")
        val outside = temporary.newFile("outside.wav").apply { writeText("keep") }
        for (id in listOf("../outside", "..\\outside", "", "a/b", "C:\\outside", "a".repeat(65))) {
            try {
                deleteRecordingFiles(root, id)
                fail("Invalid ID was accepted: $id")
            } catch (_: IllegalArgumentException) { }
        }
        assertTrue(outside.readText() == "keep")
        assertTrue(root.listFiles().orEmpty().isEmpty())
    }

    @Test fun failedDataDeletionKeepsTheCatalogAndDoesNotDeleteDirectories() {
        val root = temporary.newFolder("recordings")
        val obstruction = File(root, "take.wav").apply { mkdir() }
        val sentinel = File(obstruction, "keep.txt").apply { writeText("keep") }
        val metadata = File(root, "take.meta.json").apply { writeText("catalog") }
        try {
            deleteRecordingFiles(root, "take")
            fail("Expected deletion failure")
        } catch (_: IOException) { }
        assertTrue(sentinel.readText() == "keep")
        assertTrue(metadata.readText() == "catalog")
        assertFalse(File(root, "take.pcm.part").exists())
    }
}
