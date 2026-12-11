import { Controller } from "@hotwired/stimulus"

export default class extends Controller {
  static targets = ["input", "form", "overlay"]

  static values = {
    requireVisibleForm: Boolean,
    extensions: { type: Array, default: [".csv"] },
    mimeType: { type: String, default: "text/csv" },
    submit: { type: Boolean, default: true },
    invalidFileMessage: { type: String, default: "Please upload a valid CSV file." }
  }

  dragDepth = 0

  connect() {
    this.boundDragOver = this.dragOver.bind(this)
    this.boundDragEnter = this.dragEnter.bind(this)
    this.boundDragLeave = this.dragLeave.bind(this)
    this.boundDrop = this.drop.bind(this)

    // Listen on the document to catch drags anywhere
    document.addEventListener("dragover", this.boundDragOver)
    document.addEventListener("dragenter", this.boundDragEnter)
    document.addEventListener("dragleave", this.boundDragLeave)
    document.addEventListener("drop", this.boundDrop)
  }

  disconnect() {
    document.removeEventListener("dragover", this.boundDragOver)
    document.removeEventListener("dragenter", this.boundDragEnter)
    document.removeEventListener("dragleave", this.boundDragLeave)
    document.removeEventListener("drop", this.boundDrop)
  }

  dragEnter(event) {
    event.preventDefault()
    if (!this.canDrop) return

    this.dragDepth++
    if (this.dragDepth === 1) {
      this.overlayTarget.classList.remove("hidden")
    }
  }

  dragOver(event) {
    event.preventDefault()
  }

  dragLeave(event) {
    event.preventDefault()
    if (--this.dragDepth <= 0) this.resetOverlay()
  }

  drop(event) {
    event.preventDefault()
    this.resetOverlay()

    if (!this.canDrop) return

    const files = event.dataTransfer.files
    if (files.length === 0) return

    const file = files[0]
    const name = file.name.toLowerCase()
    if (!((this.mimeTypeValue && file.type === this.mimeTypeValue) ||
      this.extensionsValue.some(extension => name.endsWith(extension)))) {
      alert(this.invalidFileMessageValue)
      return
    }

    this.inputTarget.files = files
    if (this.submitValue) this.formTarget.requestSubmit()
  }

  get canDrop() {
    return this.hasOverlayTarget && this.hasFormTarget && this.hasInputTarget && !this.inputTarget.disabled &&
      (!this.requireVisibleFormValue || this.formTarget.getClientRects().length > 0)
  }

  resetOverlay() {
    this.dragDepth = 0
    if (this.hasOverlayTarget) this.overlayTarget.classList.add("hidden")
  }
}
