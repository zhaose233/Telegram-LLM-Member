{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeApplications #-}

module Main where

import           Utils

import           Control.Monad.IO.Class (liftIO)
import           Control.Exception

import           Data.Text                        (Text)
import qualified Data.Text                        as T
import           Data.Maybe
import           Data.Either

import           Database.SQLite.Simple   
import           Database.SQLite.Simple.ToField
import           Database.SQLite.Simple.ToRow        
import           Telegram.Bot.Simple.Eff

import           Data.Ini.Config

import           Telegram.Bot.API
import           Telegram.Bot.Simple
import           Telegram.Bot.Simple.UpdateParser (updateMessageText, updateMessageSticker)
-- import           Telegram.Bot.API.InlineMode.InlineQueryResult
-- import           Telegram.Bot.API.InlineMode.InputMessageContent (defaultInputTextMessageContent)

type Model = (Connection, Text)

data Action
  = Log Message

sql :: Query
sql = "INSERT INTO messages (msgId, Time, ChatId, Username, UserId,\
       \UserFirstName, SenderChatId, SenderChatUsername, SenderChatFirstName, ReplyId, Quote, ViaBot, content,\
       \StickerId, StickerEmoji, Photo, Video, Others) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);"

updateToAction :: Update -> Model -> Maybe Action
updateToAction update _
  | isJust $ extractUpdateMessage update = do
    msg <- extractUpdateMessage update
    Just $ Log msg
  | otherwise = Nothing

handleAction :: Action -> Model -> Eff Action Model
handleAction action (conn, admin) = case action of
  Log msg -> do
    let dbmsg = toDatabaseMessage msg
        effect :: BotM ()
        effect = do
          liftIO $ print dbmsg
          insertResult <- liftIO $ try @SomeException  $ execute conn sql dbmsg
          case insertResult of
            Left e -> do 
                        _ <- runTG $ defSendMessage (SomeChatUsername admin) (T.show e)
                        liftIO $ putStrLn $ "Error inserting message into database: " ++ show e
            _ -> liftIO $ putStrLn $ "Inserted."
 
          return ()
    eff effect
    pure (conn, admin)

initializeDB :: Connection -> IO ()
initializeDB conn = do
  putStrLn "Initializing database..."
  -- Create table if it doesn't exist
  execute_ conn "CREATE TABLE IF NOT EXISTS messages (id INTEGER PRIMARY KEY AUTOINCREMENT,\
                                                     \msgId INTEGER NOT NULL,\
                                                     \Time DATETIME NOT NULL,\
                                                     \ChatId INTEGER NOT NULL,\
                                                     \Username TEXT,\
                                                     \UserId INTEGER,\
                                                     \UserFirstName TEXT,\
                                                     \SenderChatId INTEGER,\
                                                     \SenderChatUsername TEXT,\
                                                     \SenderChatFirstName TEXT,\
                                                     \ReplyId INTEGER,\
                                                     \ViaBot TEXT,\
                                                     \Quote TEXT,\
                                                     \content TEXT,\
                                                     \StickerId TEXT,\
                                                     \StickerEmoji TEXT,\
                                                     \Photo TEXT,\
                                                     \Video TEXT,\
                                                     \Others TEXT NOT NULL);"
  putStrLn "Database initialized."

main :: IO ()
main = do
  putStrLn "LOG BOT STARTING..."

  configFile <- T.pack <$> readFile "config.ini"
  let eitherConfig = parseIniFile configFile configParser
  
  case eitherConfig of
    Left e -> putStrLn $ "ERROR: " ++ show e
    Right bc -> do
      let
        token = Token $ botToken bc
        admin = botAdmin bc
        dbFile = botDB bc

      bracket (open $ T.unpack dbFile) close $ \conn -> do
        initializeDB conn
        
        let echoBot = BotApp  { botInitialModel = (conn, admin)
                              , botAction = updateToAction
                              , botHandler = handleAction
                              , botJobs = []
                              }

        env <- defaultTelegramClientEnv token
        startBot_ echoBot env