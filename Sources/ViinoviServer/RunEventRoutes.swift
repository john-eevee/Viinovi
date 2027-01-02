import Foundation
import Hummingbird
import ServiceLifecycle
import ViinoviAdapters

extension API {
  func addEventRoutes(to router: Router<APIContext>) {
    router.get("runs/:id/events") { request, context in
      try await events(request, context: context, run: context.identifier(), workflow: nil)
    }
    router.get("runs/events") { request, context in
      try await events(request, context: context, run: nil, workflow: request.filter("workflowID"))
    }
  }

  private func events(
    _ request: Request, context: APIContext, run: UUID?, workflow: UUID?
  ) async throws -> Response {
    let cursor: Int64?
    let lastID = request.headers.first { $0.name.canonicalName == "last-event-id" }
    if let value = lastID?.value {
      guard let id = Int64(value), id >= 0 else { throw HTTPError(.badRequest) }
      cursor = id
    } else {
      cursor = nil
    }
    let feed = EventFeed(
      repository: repository.scoped(to: context.owner), run: run, workflow: workflow,
      expires: context.expires)
    let initial = try await feed.read(after: cursor)
    if initial.finished && initial.events.isEmpty && initial.snapshot == nil {
      return Response(status: .noContent)
    }
    return Response(
      status: .ok, headers: [.contentType: "text/event-stream; charset=utf-8"],
      body: ResponseBody { writer in
        try await feed.stream(initial, to: &writer)
        try await writer.finish(nil)
      })
  }
}

private struct EventFeed: Sendable {
  let repository: SQLiteArtifactRepository
  let run: UUID?
  let workflow: UUID?
  let expires: Date

  func read(after cursor: Int64?) async throws -> EventBatch {
    try await repository.runEvents(run: run, workflow: workflow, after: cursor)
  }

  func stream(_ initial: EventBatch, to writer: inout any ResponseBodyWriter) async throws {
    let wakeup = AsyncThrowingStream<Void, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let stop = repository.observeRunEvents(wakeup.continuation)
    let heartbeat = Task {
      while !Task.isCancelled {
        let delay = min(15, expires.timeIntervalSinceNow)
        guard delay > 0 else { break }
        try await Task.sleep(for: .seconds(delay))
        wakeup.continuation.yield()
      }
    }
    defer {
      heartbeat.cancel()
      stop()
      wakeup.continuation.finish()
    }
    // The initial read checked authorization before HTTP headers were sent. Catch up
    // immediately after subscribing so a commit between the two cannot be lost.
    wakeup.continuation.yield()
    var iterator = wakeup.stream.makeAsyncIterator()
    var batch = initial
    var lastWrite = ContinuousClock.now
    while Date() < expires {
      try Task.checkCancellation()
      if let snapshot = batch.snapshot {
        try await writer.write(frame("snapshot", id: batch.cursor, data: snapshot))
        lastWrite = .now
      }
      for event in batch.events {
        guard Date() < expires else { return }
        try await writer.write(frame(event.name, id: event.sequence, data: event))
        lastWrite = .now
      }
      if batch.finished { return }
      if !batch.hasMore {
        let next: Void? = try await withTaskCancellationOrGracefulShutdownHandler {
          try await iterator.next()
        } onCancelOrGracefulShutdown: {
          wakeup.continuation.finish()
        }
        guard next != nil, Date() < expires else { return }
        if lastWrite.duration(to: .now) >= .seconds(15) {
          try await writer.write(ByteBuffer(string: ": heartbeat\n\n"))
          lastWrite = .now
        }
      }
      batch = try await read(after: batch.cursor)
    }
  }

  private func frame(_ name: String, id: Int64, data: some Encodable) throws -> ByteBuffer {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    guard let json = String(bytes: try encoder.encode(data), encoding: .utf8) else {
      throw HTTPError(.internalServerError)
    }
    return ByteBuffer(string: "id: \(id)\nevent: \(name)\ndata: \(json)\n\n")
  }
}
